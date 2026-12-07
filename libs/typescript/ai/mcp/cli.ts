import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { createServer, type Server as NodeHttpServer } from 'node:http';
import { homedir } from 'node:os';
import { join, parse } from 'node:path';
import process from 'node:process';
import { layer as addressResolver } from '@effect/platform-node/NodeAddressResolver';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer as dns } from '@effect/platform-node/NodeDns';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerHttpServices, make as makeServer } from '@effect/platform-node/NodeHttpServer';
import { Unmatched } from '@rasm/search/errors';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Array, Cause, Config, ConfigProvider, Console, Context, Deferred, Duration, Effect, FileSystem, Function, Layer, Match, Option, type PlatformError, Record, Schema, Stream, String } from 'effect';
import { McpClient, type McpProtocol, McpSchema, type McpServer } from 'effect/ai';
import { Argument, CliError, CliOutput, Command, Flag, GlobalFlag, type HelpDoc } from 'effect/cli';
import { HttpBody, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, Mime } from 'effect/http';
import { AddressResolver, Host, NetAddress } from 'effect/net';
import { UserDirectories } from 'effect/persistence';
import { type RpcMessage, RpcSerialization } from 'effect/rpc';
import { Server } from '#/server';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const Subscription = Schema.Struct({ method: Schema.Literal('subscriptions/listen') });
const Called = Schema.Struct({ _tag: Schema.tag('Request'), id: Schema.Union([Schema.String, Schema.Finite]), isNotification: Schema.optionalKey(Schema.Never) });
const callProtocol = Option.getOrThrow(Array.findFirst(Server.protocols, (adapter): adapter is Extract<typeof adapter, { readonly runtime: McpProtocol.StatelessRuntimeDescriptor }> => adapter.runtime._tag === 'Stateless'));
const option = <const Name extends string, A>(name: Name, build: (flag: Name, path: readonly string[]) => Flag.Flag<A>, description: string) => GlobalFlag.Setting(name)({ flag: build(name, String.split(name, '-')).pipe(Flag.withDescription(description)) });
const schemaOption = <const Name extends string, A, I>(name: Name, base: (flag: Name) => Flag.Flag<I>, schema: Schema.Codec<A, I>, fallback: A, description: string) =>
    option(name, (flag, path) => base(flag).pipe(Flag.withSchema(schema), Flag.withFallbackConfig(Config.schema(schema, path)), Flag.withDefault(fallback)), description);
const directoryOption = <const Name extends string>(name: Name, description: string) => option(name, (flag, path) => Flag.Directory(flag).pipe(Flag.withFallbackConfig(Config.schema(Schema.String, path)), Flag.optional), description);
const trimHosts = (values: readonly string[]): readonly string[] => values.map(String.trim).filter(String.isNonEmpty);
const Settings = {
    output: directoryOption('output-dir', 'Folder of logs and files per application, platform log and cache folders when absent'),
    state: directoryOption('state-dir', 'Folder of state kept across runs, platform data folder when absent'),
    hosts: option('allowed-hosts', (flag, path) => Flag.String(flag).pipe(Flag.map(String.split(',')), Flag.withFallbackConfig(Config.Array(Schema.String, path)), Flag.withDefault(Array.empty<string>()), Flag.map(trimHosts)), 'Comma-separated Host headers accepted beyond loopback and the bound address'),
    retention: schemaOption('retention', Flag.String, Schema.DurationFromString, Duration.hours(1), 'How long an idle handle stays'),
    limit: schemaOption('notices', Flag.Int, PositiveInt, 256, 'Notices a handle keeps before the oldest drop'),
    within: schemaOption('answer-within', Flag.String, Schema.DurationFromString, Duration.seconds(50), 'How long a call runs before it returns early, its result leading a later one'),
};
const CallArguments = {
    tool: Argument.String('tool').pipe(Argument.withDescription('Name listed under TOOLS')),
    given: Argument.String('json').pipe(Argument.withSchema(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json))), Argument.withDefault({}), Argument.withDescription('Tool parameters as one JSON object')),
    handle: Flag.optional(Flag.String('handle').pipe(Flag.withDescription('Handle from an earlier result'))),
};

// --- [SERVICES] ------------------------------------------------------------------------

class Cli extends Context.Service<Cli, { readonly cache: (owner: string, kind: string) => string; readonly logs: string; readonly state: string }>()('@rasm/mcp/cli') {
    static readonly serve = <E, R, E2, R2, const Flags extends Parameters<typeof Command.withGlobalFlags>[1]>({
        manifest: { identifier, ...manifest },
        instructions,
        settings,
        address: defaultAddress,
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
            Flag.map(Option.orElse(Function.constant(defaultAddress))),
            Flag.withDescription('host:port or [IPv6]:port, every address a host name resolves to, service manager address when absent'),
        );
        const folders = Effect.flatMap(Effect.all([Settings.output, Settings.state]), resolveFolders(identifier, name));
        const telemetry = Effect.map(Effect.all([folders, GlobalFlag.LogLevel]), ([{ logs }, level]) => NodeTelemetry.layerFromConfig({ resource: { serviceName: identifier, serviceVersion: manifest.version }, target: 'file', file: join(logs, `${parse(process.execPath).name}.log`), ...Record.getSomes({ level }) }));
        const call = Command.make('call', { ...CallArguments, address: listenFlag }, runToolCall(name, manifest.version, folders)).pipe(Command.withDescription('Calls a tool of the running server, printing binary result blocks as paths of files holding them'));
        const help = describeCallHelp(name, manifest.version, listenFlag);
        const root = (scheme: Effect.Success<ReturnType<typeof Server.scheme>>) =>
            Command.make(
                scheme,
                { address: listenFlag },
                Effect.fnUntraced(
                    function* ({ address }) {
                        const [{ output, state, hosts, ...transport }, paths] = yield* Effect.all([Effect.all(Settings), folders]);
                        const directoryEnv = Record.getSomes(Record.mapKeys({ [Settings.output.id]: output, [Settings.state.id]: state }, (id) => String.constantCase(`${name}-${id}`)));
                        yield* Effect.sync(() => Object.assign(process.env, directoryEnv));
                        const serverManifest = { ...manifest, name: scheme };
                        const appLayer = Layer.provide(app, Layer.succeed(Cli)(paths));
                        yield* Option.match(address, {
                            onNone: () => HttpRouter.toHttpEffect(Server.layerStdio(serverManifest, { ...transport, instructions, state: paths.state }, appLayer)),
                            onSome: (hostPort) => serveHttp(serverManifest, { ...transport, instructions, state: paths.state, hosts, address: hostPort }, appLayer, descriptors, gracefulShutdownTimeout),
                        });
                        return yield* ending;
                    },
                    Effect.scoped,
                    Effect.provide([Layer.unwrap(telemetry), layerAead, layerSecureRandom]),
                ),
            );
        return Effect.gen(function* () {
            const [scheme, environment] = yield* Effect.all([Server.scheme(name), Effect.context<Command.Environment>()]);
            return yield* root(scheme).pipe(
                Command.withSubcommands([call]),
                Command.withGlobalFlags([...Record.values(Settings), ...settings]),
                Command.run({ version: manifest.version }),
                Effect.provideService(CliOutput.Formatter, CliOutput.defaultFormatter({ globalFlags: 'summary' })),
                Effect.provideService(CliOutput.Presenter, callPresenter(call.name, help, environment)),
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
const resolveFolders =
    (identifier: string, name: string) =>
    ([output, state]: readonly [Option.Option<string>, Option.Option<string>]) => {
        const dirs = UserDirectories.make();
        const cacheDir = Option.match(output, { onNone: () => withHomeFallback(dirs.cache(identifier)), onSome: Effect.succeed });
        const logsDir = Option.match(output, {
            onNone: () => withHomeFallback(process.platform === 'darwin' ? Effect.map(dirs.home, (home) => join(home, 'Library', 'Logs', identifier)) : dirs.state(identifier)),
            onSome: (root) => Effect.succeed(join(root, name, 'logs')),
        });
        const stateDir = Option.match(state, { onNone: () => withHomeFallback(dirs.data(identifier)), onSome: Effect.succeed });
        return Effect.map(Effect.all({ cacheDir, logs: logsDir, state: stateDir }), ({ cacheDir: resolvedCache, logs, state: resolvedState }) => ({
            cache: (owner: string, kind: string) => (Option.isSome(output) ? join(resolvedCache, owner, kind) : join(resolvedCache, kind)),
            logs,
            state: resolvedState,
        }));
    };
const formatExtension = (mimeType: string | undefined) =>
    Option.fromUndefinedOr(mimeType).pipe(
        Option.flatMap(Mime.getExtension),
        Option.map((extension) => `.${extension}`),
        Option.getOrUndefined,
    );
const connectClient = (name: string, version: string) => (hostPort: Host.HostPort) => McpClient.make({ name, version }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url: `http://${Host.formatHostPort(hostPort)}/`, protocol: callProtocol })));
const listClientTools = (client: McpClient.McpClient) => client.listTools();
const formatToolCommand = (tool: McpSchema.Tool) => ({ name: tool.name, alias: undefined, shortDescription: undefined, description: Array.headNonEmpty(String.split(tool.description ?? '', '\n')) });
const saveResultBlock = (files: FileSystem.FileSystem, results: string, toolName: string) => (data: Uint8Array, mimeType: string | undefined) =>
    files.makeDirectory(results, { recursive: true }).pipe(
        Effect.andThen(files.makeTempFile({ directory: results, prefix: `${toolName}-`, suffix: formatExtension(mimeType) })),
        Effect.tap((path) => files.writeFile(path, data)),
    );
const formatContentBlock = <E, R>(save: (data: Uint8Array, mimeType: string | undefined) => Effect.Effect<string, E, R>) =>
    Match.type<McpSchema.ContentBlock>().pipe(
        Match.discriminatorsExhaustive('type')({
            text: ({ text }) => Effect.succeed(text),
            image: ({ data, mimeType }) => save(data, mimeType),
            audio: ({ data, mimeType }) => save(data, mimeType),
            resource: ({ resource }) => (Schema.is(McpSchema.TextResourceContents)(resource) ? Effect.succeed(resource.text) : save(resource.blob, resource.mimeType)),
            resource_link: ({ uri }) => Effect.succeed(uri),
        }),
    );
const runToolCall = <R>(name: string, version: string, folders: Effect.Effect<Cli['Service'], never, R>) =>
    Effect.fnUntraced(
        function* ({ tool: target, given, handle, address }: { readonly tool: string; readonly given: Record.ReadonlyRecord<string, Schema.Json>; readonly handle: Option.Option<string>; readonly address: Option.Option<Host.HostPort> }) {
            const hostPort = yield* Effect.fromOption(address, () => new Cause.NoSuchElementError('no server address, set --listen'));
            const [client, { cache }, files] = yield* Effect.all([connectClient(name, version)(hostPort), folders, FileSystem.FileSystem]);
            const tool = yield* Unmatched.single(yield* client.listTools(), { subject: 'tool', query: Option.some(target), names: (each) => [each.name] });
            const result = yield* client.callTool({ tool, arguments: { ...given, ...Record.getSomes({ handle }) } });
            const text = (yield* Effect.forEach(result.content, formatContentBlock(saveResultBlock(files, cache(name, 'results'), tool.name)))).join('\n');
            return yield* result.isError === true ? CliError.UserError.make({ cause: result, userMessage: text }) : Console.log(text);
        },
        Effect.scoped,
        Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
    );
const describeCallHelp = (name: string, version: string, listenFlag: Flag.Flag<Option.Option<Host.HostPort>>) =>
    Effect.fnUntraced(function* (doc: HelpDoc.HelpDoc) {
        const [, address] = yield* listenFlag.parse({ flags: {}, arguments: [] });
        const availableTools = yield* address.pipe(Effect.fromOption, Effect.flatMap(connectClient(name, version)), Effect.flatMap(listClientTools), Effect.scoped, Effect.provide(layerNodeHttpOptions({ keepAlive: true })), Effect.option);
        const missing = Option.match(address, { onNone: () => 'No server address, set --listen', onSome: (hostPort) => `No server at ${Host.formatHostPort(hostPort)}, start one with ${name}` });
        return Option.match(availableTools, {
            onNone: () => ({ ...doc, description: [doc.description, missing].join('\n  ') }),
            onSome: (tools) => {
                const commands = Array.map(tools, formatToolCommand);
                return Array.isReadonlyArrayNonEmpty(commands) ? { ...doc, subcommands: [{ group: 'TOOLS', commands }] } : doc;
            },
        });
    });
const callPresenter = <E>(callName: string, help: (doc: HelpDoc.HelpDoc) => Effect.Effect<HelpDoc.HelpDoc, E, Command.Environment>, environment: Context.Context<Command.Environment>): CliOutput.Presenter => ({
    present: (event) =>
        event._tag !== 'Version' && Option.contains(Array.last(event.commandPath), callName)
            ? help(event.helpDoc).pipe(
                  Effect.orElseSucceed(() => event.helpDoc),
                  Effect.provideContext(environment),
                  Effect.flatMap((helpDoc) => CliOutput.defaultPresenter.present({ ...event, helpDoc })),
              )
            : CliOutput.defaultPresenter.present(event),
});
const fdListenOption = (fd: number) => ({ fd });
const inetListenOption = (address: NetAddress.InetAddress & { readonly port: number }) => ({ host: NetAddress.formatHost(address), port: address.port });
const closeStoppedIdle = (servers: readonly { readonly server: NodeHttpServer }[]) => () => servers.filter(({ server }) => !server.listening).forEach(({ server }) => server.closeIdleConnections());
const serveHttp = Effect.fnUntraced(function* <E, R>(manifest: Parameters<typeof Server.layerHttp>[0], settings: Omit<Parameters<typeof Server.layerHttp>[1], 'draining'>, appLayer: Layer.Layer<never, E, R>, descriptors: Option.Option<readonly number[]>, gracefulShutdownTimeout: Option.Option<Duration.Duration>) {
    const [httpServices, draining] = yield* Effect.all([Layer.build(layerHttpServices), Deferred.make<void>()]);
    const building = HttpRouter.toHttpEffect(Server.layerHttp(manifest, { ...settings, draining }, appLayer)).pipe(
        Effect.provideContext(httpServices),
        Effect.catchCause((cause) => {
            const message = Cause.pretty(cause);
            const serialization = RpcSerialization.jsonRpc({ strict: true });
            const parser = serialization.makeUnsafe();
            const unavailable = HttpServerResponse.text(message, { status: 503 });
            const exit: RpcMessage.ResponseExitEncoded['exit'] = { _tag: 'Failure', cause: [{ _tag: 'Fail', error: McpSchema.InternalError.make({ message }) }] };
            const answered = Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const body = yield* request.text;
                const messages = yield* Effect.try({ try: () => parser.decode(body), catch: (error) => new Cause.UnknownError(error, `${request.method} ${request.url} holds no JSON-RPC message`) });
                const encoded = parser.encode(messages.filter(Schema.is(Called)).map(({ id }): RpcMessage.ResponseExitEncoded => ({ _tag: 'Exit', requestId: id, exit })));
                return encoded === undefined ? HttpServerResponse.empty({ status: 202 }) : HttpServerResponse.raw(encoded, { contentType: serialization.contentType });
            });
            return Effect.andThen(
                Effect.logError('application failed to start', cause),
                HttpRouter.toHttpEffect(Layer.mergeAll(HttpRouter.add('POST', '/', answered), HttpRouter.add('GET', '/', unavailable), HttpRouter.add('DELETE', '/', unavailable), HttpRouter.add('*', '/handles/*', unavailable))),
            );
        }),
    );
    const handler = yield* Deferred.make<Effect.Success<typeof building>>();
    const listening = yield* Option.filter(descriptors, Array.isReadonlyArrayNonEmpty).pipe(
        Option.match({
            onSome: (fds) => Effect.succeed(Array.map(fds, fdListenOption)),
            onNone: () => AddressResolver.AddressResolver.use((resolver) => Effect.map(resolver.resolve(settings.address), Array.map(inetListenOption))).pipe(Effect.provide(Layer.provide(addressResolver, dns))),
        }),
    );
    const servers = Array.map(listening, (listen) => ({ listen, server: createServer() }));
    const closeIdle = closeStoppedIdle(servers);
    yield* Effect.acquireRelease(
        Effect.sync(() => subscribe('http.server.response.finish', closeIdle)),
        Function.constant(Effect.sync(() => unsubscribe('http.server.response.finish', closeIdle))),
    );
    const handleRequest = Effect.gen(function* () {
        const response = yield* yield* Deferred.await(handler);
        const { body } = response;
        if (body._tag === 'Stream' && (yield* HttpServerRequest.schemaBodyJson(Subscription).pipe(Effect.isSuccess))) {
            return HttpServerResponse.setBody(response, HttpBody.stream(Stream.interruptWhen(body.stream, Deferred.await(draining)), body.contentType, body.contentLength));
        }
        return response;
    });
    const startServer = Effect.fnUntraced(function* ({ listen, server }: (typeof servers)[number]) {
        const http = yield* makeServer(Function.constant(server), { ...listen, ...Record.getSomes({ gracefulShutdownTimeout }) }).pipe(Effect.provideContext(httpServices));
        yield* http.serve(handleRequest);
        yield* Effect.provideService(HttpServer.logAddress, HttpServer.HttpServer, http);
    });
    yield* Effect.forEach(servers, startServer, { discard: true });
    yield* Effect.addFinalizer(() => Deferred.succeed(draining, undefined).pipe(Effect.asVoid));
    yield* Deferred.succeed(handler, yield* building);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cli };
