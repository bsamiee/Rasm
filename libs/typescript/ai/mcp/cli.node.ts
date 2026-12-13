import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { createServer } from 'node:http';
import { homedir } from 'node:os';
import { join, parse } from 'node:path';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeAddressResolver';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layerConfig } from '@effect/platform-node/NodeDns';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerHttpServices, make } from '@effect/platform-node/NodeHttpServer';
import { SearchError } from '@rasm/search/errors';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Array, Cause, Config, ConfigProvider, Console, Context, Deferred, Duration, Effect, FileSystem, Function, Layer, Match, Option, type PlatformError, Record, Schema, Stream, String, Struct } from 'effect';
import { McpClient, type McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { Argument, CliError, CliOutput, Command, Flag, GlobalFlag } from 'effect/cli';
import { HttpBody, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus, Mime } from 'effect/http';
import { AddressResolver, Host, NetAddress } from 'effect/net';
import { UserDirectories } from 'effect/persistence';
import { type RpcMessage, RpcSerialization } from 'effect/rpc';
import { HandleStore } from '#/handle-store.node';
import { Server } from '#/server';

// --- [MODELS] --------------------------------------------------------------------------

const Subscription = Schema.Struct({ method: Schema.Literal('subscriptions/listen') });
const Called = Schema.Struct({ _tag: Schema.tag('Request'), id: Schema.Union([Schema.String, Schema.Finite]), isNotification: Schema.optionalKey(Schema.Never) });
const isCalled = Schema.is(Called);
const isTextResource = Schema.is(McpSchema.TextResourceContents);
const callProtocol = Option.getOrThrow(Array.findFirst(Server.protocols, (adapter): adapter is Extract<typeof adapter, { readonly runtime: McpProtocol.StatelessRuntimeDescriptor }> => adapter.runtime._tag === 'Stateless'));
const option = <const Name extends string, A>(name: Name, build: (flag: Name, path: readonly string[]) => Flag.Flag<A>, description: string) => GlobalFlag.Setting(name)({ flag: build(name, String.split(name, '-')).pipe(Flag.withDescription(description)) });
const schemaOption = <const Name extends string, A, I>(name: Name, { base, schema, fallback }: { readonly base: (flag: Name) => Flag.Flag<I>; readonly schema: Schema.Codec<A, I>; readonly fallback: A }, description: string) =>
    option(name, (flag, path) => base(flag).pipe(Flag.withSchema(schema), Flag.withFallbackConfig(Config.schema(schema, path)), Flag.withDefault(fallback)), description);
const directoryOption = <const Name extends string>(name: Name, description: string) => option(name, (flag, path) => Flag.Directory(flag).pipe(Flag.withFallbackConfig(Config.schema(Schema.String, path)), Flag.optional), description);
const Settings = {
    output: directoryOption('output-dir', 'Folder of logs and files per application, platform log and cache folders when absent'),
    state: directoryOption('state-dir', 'Folder of state kept across runs, platform data folder when absent'),
    hosts: option(
        'allowed-hosts',
        (flag, path) =>
            Flag.String(flag).pipe(
                Flag.map(String.split(',')),
                Flag.withFallbackConfig(Config.Array(Schema.String, path)),
                Flag.withDefault(Array.empty<string>()),
                Flag.map((values: readonly string[]) => values.values().map(String.trim).filter(String.isNonEmpty).toArray()),
            ),
        'Comma-separated Host headers accepted beyond loopback and the bound address',
    ),
    retention: schemaOption('retention', { base: Flag.String, schema: Schema.DurationFromString, fallback: Duration.hours(1) }, 'How long an idle handle stays'),
    limit: schemaOption('notices', { base: Flag.Int, schema: Schema.Int.check(Schema.isGreaterThan(0)), fallback: 256 }, 'Notices a handle keeps before the oldest drop'),
    within: schemaOption('answer-within', { base: Flag.String, schema: Schema.DurationFromString, fallback: Duration.seconds(50) }, 'How long a call runs before it returns early, its result leading a later one'),
};
const CallArguments = {
    tool: Argument.String('tool').pipe(Argument.withDescription('Name listed under TOOLS')),
    given: Argument.String('json').pipe(Argument.withSchema(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json))), Argument.withDefault({}), Argument.withDescription('Tool parameters as one JSON object')),
    handle: Flag.optional(Flag.String('handle').pipe(Flag.withDescription('Handle from an earlier result'))),
};

// --- [SERVICES] ------------------------------------------------------------------------

class Cli extends Context.Service<Cli, { readonly cache: (owner: string, kind: string) => string; readonly logs: string; readonly state: string }>()('@rasm/mcp/cli.node/Cli') {
    static readonly serve = <E, R, E2, R2, const Flags extends Parameters<typeof Command.withGlobalFlags>[1]>({
        manifest: { identifier, ...manifest },
        instructions,
        settings,
        address,
        descriptors,
        gracefulShutdownTimeout,
        provider,
        app,
        ending,
    }: {
        readonly manifest: Pick<Parameters<typeof McpServer.layerHttp>[0], 'version' | 'description' | 'websiteUrl' | 'icons' | 'extensions' | 'cacheHints'> & { readonly identifier: string };
        readonly instructions: readonly string[];
        readonly settings: Flags;
        readonly address: Option.Option<Host.HostPort>;
        readonly descriptors: Option.Option<readonly number[]>;
        readonly gracefulShutdownTimeout: Option.Option<Duration.Duration>;
        readonly provider: ConfigProvider.ConfigProvider;
        readonly app: Layer.Layer<never, E, R>;
        readonly ending: Effect.Effect<never, E2, R2>;
    }) => {
        const name = Array.lastNonEmpty(String.split(identifier, '.'));
        const listenFlag = Flag.String('listen').pipe(
            Flag.withSchema(Schema.HostPortFromString),
            Flag.withFallbackConfig(Config.schema(Schema.HostPortFromString, 'listen')),
            Flag.optional,
            Flag.map(Option.orElse(Function.constant(address))),
            Flag.withDescription('host:port or [IPv6]:port, every address a host name resolves to, service manager address when absent'),
        );
        const folders = Effect.flatMap(Effect.all([Settings.output, Settings.state]), ([output, state]) => {
            const dirs = UserDirectories.make();
            return Effect.all({
                cache: Option.match(output, { onNone: () => withHomeFallback(dirs.cache(identifier)), onSome: Effect.succeed }),
                logs: Option.match(output, {
                    onNone: () => withHomeFallback(process.platform === 'darwin' ? Effect.map(dirs.home, (home) => join(home, 'Library', 'Logs', identifier)) : dirs.state(identifier)),
                    onSome: (root) => Effect.succeed(join(root, name, 'logs')),
                }),
                state: Option.match(state, { onNone: () => withHomeFallback(dirs.data(identifier)), onSome: Effect.succeed }),
            }).pipe(Effect.map(Struct.evolve({ cache: (root: string) => (owner: string, kind: string) => (Option.isSome(output) ? join(root, owner, kind) : join(root, kind)) })));
        });
        const telemetry = Effect.map(Effect.all([folders, GlobalFlag.LogLevel]), ([{ logs }, level]) => NodeTelemetry.layerFromConfig({ resource: { serviceName: identifier, serviceVersion: manifest.version }, target: 'file', file: join(logs, `${parse(process.execPath).name}.log`), ...Record.getSomes({ level }) }));
        const call = Command.make(
            'call',
            { ...CallArguments, address: listenFlag },
            Effect.fnUntraced(
                function* (args: { readonly tool: string; readonly given: Record.ReadonlyRecord<string, Schema.Json>; readonly handle: Option.Option<string>; readonly address: Option.Option<Host.HostPort> }) {
                    const { tool: target, given, handle } = args;
                    const hostPort = yield* Effect.fromOption(args.address, () => CliError.UserError.make({ cause: 'no server address', userMessage: 'No server address, set --listen' }));
                    const [client, { cache }, files] = yield* Effect.all([connectClient(name, manifest.version)(hostPort), folders, FileSystem.FileSystem]);
                    const tool = yield* SearchError.single(yield* client.listTools(), { subject: 'tool', query: Option.some(target), names: (each) => [each.name] });
                    const result = yield* client.callTool({ tool, arguments: { ...given, ...Record.getSomes({ handle }) } });
                    const results = cache(name, 'results');
                    const save = (data: Uint8Array, mimeType: string | undefined) =>
                        files.makeDirectory(results, { recursive: true }).pipe(
                            Effect.andThen(
                                files.makeTempFile({
                                    directory: results,
                                    prefix: `${tool.name}-`,
                                    suffix: Option.fromUndefinedOr(mimeType).pipe(
                                        Option.flatMap(Mime.getExtension),
                                        Option.map((extension) => `.${extension}`),
                                        Option.getOrUndefined,
                                    ),
                                }),
                            ),
                            Effect.tap((path) => files.writeFile(path, data)),
                        );
                    const printed = (yield* Effect.forEach(
                        result.content,
                        Match.type<McpSchema.ContentBlock>().pipe(
                            Match.discriminatorsExhaustive('type')({
                                text: ({ text }) => Effect.succeed(text),
                                image: ({ data, mimeType }) => save(data, mimeType),
                                audio: ({ data, mimeType }) => save(data, mimeType),
                                resource: ({ resource }) => (isTextResource(resource) ? Effect.succeed(resource.text) : save(resource.blob, resource.mimeType)),
                                resource_link: ({ uri }) => Effect.succeed(uri),
                            }),
                        ),
                    )).join('\n');
                    return yield* result.isError === true ? CliError.UserError.make({ cause: result, userMessage: printed }) : Console.log(printed);
                },
                Effect.scoped,
                Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
            ),
        ).pipe(Command.withDescription('Calls a tool of the running server, printing binary result blocks as paths of files holding them'));
        return Effect.gen(function* () {
            const [scheme, environment] = yield* Effect.all([Server.scheme(name), Effect.context<Command.Environment>()]);
            return yield* Command.make(
                scheme,
                { listen: listenFlag },
                Effect.fnUntraced(
                    function* ({ listen }) {
                        const [{ output, state, hosts, ...transport }, paths] = yield* Effect.all([Effect.all(Settings), folders]);
                        const directoryEnv = Record.getSomes(Record.mapKeys({ [Settings.output.id]: output, [Settings.state.id]: state }, (id) => String.constantCase(`${name}-${id}`)));
                        yield* Effect.sync(() => Object.assign(process.env, directoryEnv));
                        const serverManifest = { ...manifest, name: scheme };
                        const appLayer = Layer.provide(app, Layer.succeed(Cli)(paths));
                        yield* Option.match(listen, {
                            onNone: () => Server.prepare(serverManifest, { ...transport, instructions, state: paths.state }, appLayer).pipe(Effect.map(McpServer.layerStdio), Layer.unwrap, Layer.provide([McpServer.McpServer.layer, HandleStore.layer]), HttpRouter.toHttpEffect),
                            onSome: (hostPort) => serveHttp(serverManifest, { ...transport, instructions, state: paths.state, hosts, address: hostPort }, { app: appLayer, descriptors, gracefulShutdownTimeout }),
                        });
                        return yield* ending;
                    },
                    Effect.scoped,
                    Effect.provide([Layer.unwrap(telemetry), layerAead, layerSecureRandom]),
                ),
            ).pipe(
                Command.withSubcommands([call]),
                Command.withGlobalFlags([...Record.values(Settings), ...settings]),
                Command.run({ version: manifest.version }),
                Effect.provideService(CliOutput.Formatter, CliOutput.defaultFormatter({ globalFlags: 'summary' })),
                Effect.provideService(CliOutput.Presenter, {
                    present: (event) =>
                        event._tag !== 'Version' && Option.contains(Array.last(event.commandPath), call.name)
                            ? Effect.gen(function* () {
                                  const [, listened] = yield* listenFlag.parse({ flags: {}, arguments: [] });
                                  const listed = yield* listened.pipe(
                                      Effect.fromOption,
                                      Effect.flatMap(connectClient(name, manifest.version)),
                                      Effect.flatMap((client) => client.listTools()),
                                      Effect.scoped,
                                      Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
                                      Effect.option,
                                  );
                                  return Option.match(listed, {
                                      onNone: () => ({ ...event.helpDoc, description: [event.helpDoc.description, Option.match(listened, { onNone: () => 'No server address, set --listen', onSome: (hostPort) => `No server at ${Host.formatHostPort(hostPort)}, start one with ${name}` })].join('\n  ') }),
                                      onSome: (tools) =>
                                          Array.match(tools, {
                                              onEmpty: () => event.helpDoc,
                                              onNonEmpty: (shown) => ({ ...event.helpDoc, subcommands: [{ group: 'TOOLS', commands: Array.map(shown, (tool) => ({ name: tool.name, alias: undefined, shortDescription: undefined, description: Array.headNonEmpty(String.split(tool.description ?? '', '\n')) })) }] }),
                                          }),
                                  });
                              }).pipe(
                                  Effect.orElseSucceed(() => event.helpDoc),
                                  Effect.provideContext(environment),
                                  Effect.flatMap((helpDoc) => CliOutput.defaultPresenter.present({ ...event, helpDoc })),
                              )
                            : CliOutput.defaultPresenter.present(event),
                }),
            );
        }).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase, ConfigProvider.orElse(provider), ConfigProvider.orElse(ConfigProvider.fromEnv()))));
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withHomeFallback = <A>(effect: Effect.Effect<A, PlatformError.PlatformError>) =>
    effect.pipe(
        Effect.catchReason('PlatformError', 'NotFound', () => {
            const home = homedir();
            return Effect.provideService(effect, ConfigProvider.ConfigProvider, ConfigProvider.fromEnv({ env: { ...process.env, HOME: home, USERPROFILE: home } }));
        }),
        Effect.orDie,
    );
const connectClient = (name: string, version: string) => (hostPort: Host.HostPort) => McpClient.make({ name, version }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url: `http://${Host.formatHostPort(hostPort)}/`, protocol: callProtocol })));
const serveHttp = Effect.fnUntraced(function* <E, R>(
    manifest: Parameters<typeof Server.routes>[0],
    settings: Omit<Parameters<typeof Server.routes>[1], 'draining'>,
    { app, descriptors, gracefulShutdownTimeout }: { readonly app: Layer.Layer<never, E, R>; readonly descriptors: Option.Option<readonly number[]>; readonly gracefulShutdownTimeout: Option.Option<Duration.Duration> },
) {
    const [httpServices, draining] = yield* Effect.all([Layer.build(layerHttpServices), Deferred.make<void>()]);
    const building = Server.routes(manifest, { ...settings, draining }, app).pipe(
        Layer.unwrap,
        Layer.provide([McpServer.McpServer.layer, HandleStore.layer]),
        HttpRouter.toHttpEffect,
        Effect.provideContext(httpServices),
        Effect.catchCause((cause) => {
            const message = Cause.pretty(cause);
            const serialization = RpcSerialization.jsonRpc({ strict: true });
            const parser = serialization.makeUnsafe();
            const unavailable = HttpServerResponse.text(message, { status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const exit: RpcMessage.ResponseExitEncoded['exit'] = { _tag: 'Failure', cause: [{ _tag: 'Fail', error: McpSchema.InternalError.make({ message }) }] };
            const answered = Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const body = yield* request.text;
                const messages = yield* Effect.try({ try: () => parser.decode(body), catch: (error) => McpSchema.ParseError.make({ message: `${request.method} ${request.url} holds no JSON-RPC message`, data: error }) });
                const encoded = parser.encode(messages.filter(isCalled).map(({ id }): RpcMessage.ResponseExitEncoded => ({ _tag: 'Exit', requestId: id, exit })));
                return encoded === undefined ? HttpServerResponse.empty({ status: HttpStatus.fromLiteral('Accepted') }) : HttpServerResponse.raw(encoded, { contentType: serialization.contentType });
            });
            return Effect.andThen(Effect.logError('application failed to start', cause), HttpRouter.toHttpEffect(Layer.mergeAll(HttpRouter.add('POST', '/', answered), HttpRouter.add('GET', '/', unavailable), HttpRouter.add('DELETE', '/', unavailable))));
        }),
    );
    const handler = yield* Deferred.make<Effect.Success<typeof building>>();
    const listening = yield* Option.filter(descriptors, Array.isReadonlyArrayNonEmpty).pipe(
        Option.match({
            onSome: (fds) => Effect.succeed(Array.map(fds, (fd) => ({ fd }))),
            onNone: () =>
                AddressResolver.AddressResolver.use((resolver) =>
                    Effect.map(
                        resolver.resolve(settings.address),
                        Array.map((resolved) => ({ host: NetAddress.formatHost(resolved), port: resolved.port })),
                    ),
                ).pipe(Effect.provide(Layer.provide(layer, Layer.orDie(layerConfig({}))))),
        }),
    );
    const servers = Array.map(listening, (listen) => ({ listen, server: createServer() }));
    const closeIdle = () => servers.filter(({ server }) => !server.listening).forEach(({ server }) => server.closeIdleConnections());
    yield* Effect.acquireRelease(
        Effect.sync(() => subscribe('http.server.response.finish', closeIdle)),
        Function.constant(Effect.sync(() => unsubscribe('http.server.response.finish', closeIdle))),
    );
    const handleRequest = Effect.gen(function* () {
        const response = yield* yield* Deferred.await(handler);
        return Match.value({ body: response.body, subscribed: yield* HttpServerRequest.schemaBodyJson(Subscription).pipe(Effect.isSuccess) }).pipe(
            Match.when({ body: { _tag: 'Stream' }, subscribed: true }, ({ body }) => HttpServerResponse.setBody(response, HttpBody.stream(Stream.interruptWhen(body.stream, Deferred.await(draining)), body.contentType, body.contentLength))),
            Match.orElse(() => response),
        );
    });
    yield* Effect.forEach(
        servers,
        Effect.fnUntraced(function* ({ listen, server }: (typeof servers)[number]) {
            const http = yield* make(Function.constant(server), { ...listen, ...Record.getSomes({ gracefulShutdownTimeout }) }).pipe(Effect.provideContext(httpServices));
            yield* http.serve(handleRequest);
            yield* Effect.provideService(HttpServer.logAddress, HttpServer.HttpServer, http);
        }),
        { discard: true },
    );
    yield* Effect.addFinalizer(() => Deferred.succeed(draining, undefined).pipe(Effect.asVoid));
    yield* Deferred.succeed(handler, yield* building);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cli };
