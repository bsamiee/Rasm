import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { createServer } from 'node:http';
import { uptime } from 'node:os';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeAddressResolver';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer as dnsLayer } from '@effect/platform-node/NodeDns';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layer as httpPlatformLayer } from '@effect/platform-node/NodeHttpPlatform';
import { make } from '@effect/platform-node/NodeHttpServer';
import { layer as sqliteLayer } from '@effect/sql-sqlite-node/SqliteClient';
import { nodeConfigProvider } from '@rasm/process/config-provider.node';
import { lookup } from '@rasm/search/lookup';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, type Cause, Config, ConfigProvider, Console, Context, DateTime, Deferred, Duration, Effect, FileSystem, Function, Layer, Match, Option, Path, type PlatformError, Record, Schema, type Scope, String, Struct } from 'effect';
import { McpClient, type McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { Argument, CliError, CliOutput, Command, Flag, GlobalFlag } from 'effect/cli';
import { Etag, HttpRouter, HttpServer, Mime } from 'effect/http';
import { AddressResolver, Host, NetAddress } from 'effect/net';
import { KeyValueStore, UserDirectories } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Server } from '#/server';

// --- [VALUES] --------------------------------------------------------------------------

const callProtocol = Option.getOrThrow(Array.findFirst(Server.protocols, (adapter): adapter is Extract<typeof adapter, { readonly runtime: McpProtocol.StatelessRuntimeDescriptor }> => adapter.runtime._tag === 'Stateless'));

// --- [TYPES] ---------------------------------------------------------------------------

type StdioTransport = Pick<Parameters<typeof McpServer.runStdio>[0], 'protocols' | 'extensions' | 'cacheHints' | 'onStdinEnd' | 'maxBufferSize'>;
interface Listener {
    readonly fd: number;
    readonly transfer: () => void;
}

class Cli extends Context.Service<Cli, { readonly identifier: string; readonly cache: (owner: string, kind: string) => string; readonly logs: string; readonly state: string }>()('@rasm/mcp/cli.node/Cli') {
    static readonly setting = <const Name extends string, A, I>(name: Name, { base, schema, fallback }: { readonly base: (flag: Name) => Flag.Flag<I>; readonly schema: Schema.Codec<A, I>; readonly fallback: A }, description: string) =>
        option(name, (flag, path) => base(flag).pipe(Flag.withSchema(schema), Flag.withFallbackConfig(Config.schema(schema, path)), Flag.withDefault(fallback)), description);

    static readonly serve = <A, E, R, E2 = never, R2 = never, E3 = never, R3 = never, const Flags extends Parameters<typeof Command.withGlobalFlags>[1] = readonly []>({
        identifier,
        registrations,
        settings,
        address,
        activate = Effect.succeedNone,
        gracefulShutdownTimeout,
        configProvider,
        ended,
        telemetry = NodeTelemetry.layer,
        protocols = Server.protocols,
        extensions,
        cacheHints,
        onStdinEnd = 'interrupt',
        maxBufferSize,
        ...served
    }: Pick<StdioTransport, 'onStdinEnd' | 'maxBufferSize'> &
        Omit<Parameters<typeof Server.layerHttp<A, E, R>>[0], 'name' | 'store' | 'path' | 'address' | 'hosts' | 'retention' | 'notices' | 'answerWithin' | 'endedBefore'> & {
            readonly identifier: string;
            readonly settings?: Flags | undefined;
            readonly address?: Host.HostPort | undefined;
            readonly activate?: Effect.Effect<Option.Option<readonly Listener[]>, PlatformError.PlatformError, Scope.Scope> | undefined;
            readonly gracefulShutdownTimeout?: Duration.Input | undefined;
            readonly configProvider?: ConfigProvider.ConfigProvider | undefined;
            readonly ended?: Effect.Effect<void, E2, R2> | undefined;
            readonly telemetry?: ((...options: Parameters<typeof NodeTelemetry.layer>) => Layer.Layer<never, E3, R3>) | undefined;
        }) => {
        const name = Array.lastNonEmpty(String.split(identifier, '.'));
        const managed = Option.fromUndefinedOr(address);
        const statedAddress = Flag.String('listen').pipe(Flag.withSchema(Schema.HostPortFromString), Flag.withFallbackConfig(Config.schema(Schema.HostPortFromString, 'listen')), Flag.optional);
        const listenFlag = statedAddress.pipe(
            Flag.withDescription('host:port or [IPv6]:port, every address a host name resolves to. When absent the sockets a service manager hands over, else stdio, which serves no routes of the application'),
        );
        const serverFlag = statedAddress.pipe(Flag.map(Option.orElse(() => managed)), Flag.withDescription('host:port or [IPv6]:port of the running server, service manager address when absent'));
        const folders = Effect.flatMap(Effect.all([Settings.output, Settings.state, Path.Path]), ([output, state, path]) => {
            const dirs = UserDirectories.make();
            return Effect.all({
                cache: Option.match(output, { onNone: () => dirs.cache(identifier), onSome: Effect.succeed }),
                logs: Option.match(output, { onNone: () => NodeTelemetry.logDirectory(identifier), onSome: (root) => Effect.succeed(path.join(root, name, 'logs')) }),
                state: Option.match(state, { onNone: () => dirs.data(identifier), onSome: Effect.succeed }),
            }).pipe(Effect.orDie, Effect.map(Struct.evolve({ cache: (root: string) => (owner: string, kind: string) => (Option.isSome(output) ? path.join(root, owner, kind) : path.join(root, kind)) })));
        });
        const logging = Effect.gen(function* () {
            const [{ logs }, level, path] = yield* Effect.all([folders, GlobalFlag.LogLevel, Path.Path]);
            const options = yield* NodeTelemetry.environment({ resource: { serviceName: identifier, serviceVersion: served.version }, file: { path: path.join(logs, `${path.parse(process.execPath).name}.log`) } });
            return telemetry({ ...options, ...Record.getSomes({ level }) });
        }).pipe(Effect.orDie);
        const call = Command.make(
            'call',
            { ...CallArguments, address: serverFlag },
            Effect.fnUntraced(
                function* (args: { readonly tool: string; readonly parameters: Record.ReadonlyRecord<string, Schema.Json>; readonly handle: Option.Option<string>; readonly address: Option.Option<Host.HostPort> }) {
                    const { tool: target, parameters, handle } = args;
                    const hostPort = yield* Effect.fromOption(args.address, () => CliError.UserError.make({ cause: 'no server address', userMessage: 'No server address, set --listen' }));
                    const [client, { cache }, files] = yield* Effect.all([connectClient(name, served.version)(hostPort), folders, FileSystem.FileSystem]);
                    const tool = yield* lookup(yield* client.listTools(), { subject: 'tool', name: target, names: (each) => [each.name] });
                    const result = yield* client.callTool({ tool, arguments: { ...parameters, ...Record.getSomes({ handle }) } });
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
                    const output = (yield* Effect.forEach(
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
                    return yield* result.isError === true ? CliError.UserError.make({ cause: result, userMessage: output }) : Console.log(output);
                },
                Effect.scoped,
                Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
            ),
        ).pipe(Command.withDescription('Calls a tool of the running server, printing binary result blocks as paths of files holding them'));
        const serve = Effect.fnUntraced(
            function* ({ listen }: { readonly listen: Option.Option<Host.HostPort> }) {
                const [{ output, state, hosts, ...answers }, paths] = yield* Effect.all([Effect.all(Settings), folders]);
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                yield* fs.makeDirectory(paths.state, { recursive: true });
                const environment = Record.getSomes(Record.mapKeys({ [Settings.output.id]: output, [Settings.state.id]: state }, (id) => String.constantCase(`${name}-${id}`)));
                const options = {
                    ...served,
                    ...answers,
                    name,
                    endedBefore: DateTime.subtractDuration(yield* DateTime.now, Duration.seconds(uptime())),
                    store: KeyValueStore.layerSql({ table: 'stored_values' }).pipe(Layer.provide(sqliteLayer({ filename: path.join(paths.state, 'handles.sqlite') }))),
                    registrations: registrations.pipe(Layer.provide(Layer.succeed(Cli)({ identifier, ...paths })), Layer.updateService(ChildProcessSpawner.ChildProcessSpawner, extendEnvironment(environment))),
                };
                const descriptors = yield* Option.isNone(listen) && Option.isSome(managed) ? activate : Effect.succeedNone;
                const listening = Option.orElse(listen, () => Option.flatMap(descriptors, () => managed));
                return yield* Option.match(listening, {
                    onNone: () => serveStdio(Server.layer(options), { protocols, extensions, cacheHints, onStdinEnd, maxBufferSize }, ended),
                    onSome: (hostPort) => serveHttp(Server.layerHttp({ ...options, protocols, extensions, cacheHints, hosts, address: hostPort, path: '/' }), { address: hostPort, descriptors: Option.getOrUndefined(descriptors), gracefulShutdownTimeout, ending: ended }),
                });
            },
            Effect.scoped,
            Effect.provide([Layer.unwrap(logging), layerAead, layerSecureRandom]),
        );
        return Effect.flatMap(Effect.context<Command.Environment>(), (environment) =>
            Command.make(name, { listen: listenFlag }, serve).pipe(
                Command.withSubcommands([call]),
                Command.withGlobalFlags([...Record.values(Settings), ...(settings ?? [])]),
                Command.run({ version: served.version }),
                Effect.provideService(CliOutput.Formatter, CliOutput.defaultFormatter({ globalFlags: 'summary' })),
                Effect.provideService(CliOutput.Presenter, {
                    present: (event) =>
                        event._tag !== 'Version' && Option.contains(Array.last(event.commandPath), call.name)
                            ? Effect.gen(function* () {
                                  const [, listenAddress] = yield* serverFlag.parse({ flags: {}, arguments: [] });
                                  const listing = yield* listenAddress.pipe(
                                      Effect.fromOption,
                                      Effect.flatMap(connectClient(name, served.version)),
                                      Effect.flatMap((client) => client.listTools()),
                                      Effect.scoped,
                                      Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
                                      Effect.option,
                                  );
                                  return Option.match(listing, {
                                      onNone: () => ({ ...event.helpDoc, description: [event.helpDoc.description, Option.match(listenAddress, { onNone: () => 'No server address, set --listen', onSome: (hostPort) => `No server at ${Host.formatHostPort(hostPort)}, start one with ${name}` })].join('\n  ') }),
                                      onSome: (tools) =>
                                          Array.match(tools, {
                                              onEmpty: () => event.helpDoc,
                                              onNonEmpty: (entries) => ({ ...event.helpDoc, subcommands: [{ group: 'TOOLS', commands: Array.map(entries, (tool) => ({ name: tool.name, alias: undefined, shortDescription: undefined, description: Array.headNonEmpty(String.split(tool.description ?? '', '\n')) })) }] }),
                                          }),
                                  });
                              }).pipe(
                                  Effect.orElseSucceed(() => event.helpDoc),
                                  Effect.provideContext(environment),
                                  Effect.flatMap((helpDoc) => CliOutput.defaultPresenter.present({ ...event, helpDoc })),
                              )
                            : CliOutput.defaultPresenter.present(event),
                }),
            ),
        ).pipe(Effect.provideService(ConfigProvider.ConfigProvider, nodeConfigProvider({ name, providers: Array.fromNullishOr(configProvider) })));
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTextResource = Schema.is(McpSchema.TextResourceContents);
const option = <const Name extends string, A>(name: Name, build: (flag: Name, path: readonly string[]) => Flag.Flag<A>, description: string) => GlobalFlag.Setting(name)({ flag: build(name, String.split(name, '-')).pipe(Flag.withDescription(description)) });
const directoryOption = <const Name extends string>(name: Name, description: string) => option(name, (flag, path) => Flag.Directory(flag).pipe(Flag.withFallbackConfig(Config.schema(Schema.String, path)), Flag.optional), description);

const connectClient = (name: string, version: string) => (hostPort: Host.HostPort) => McpClient.make({ name, version }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url: `http://${Host.formatHostPort(hostPort)}/`, protocol: callProtocol })));
const extendEnvironment = (environment: Record.ReadonlyRecord<string, string>) => (spawner: ChildProcessSpawner.ChildProcessSpawner['Service']) => {
    const extend = (command: ChildProcess.Command): ChildProcess.Command =>
        ChildProcess.isStandardCommand(command)
            ? ChildProcess.make(command.command, command.args, { ...command.options, env: { ...command.options.env, ...environment }, extendEnv: command.options.env === undefined || command.options.extendEnv === true })
            : ChildProcess.pipeTo(extend(command.left), extend(command.right), command.options);
    return Record.isEmptyReadonlyRecord(environment) ? spawner : ChildProcessSpawner.make((command) => spawner.spawn(extend(command)));
};

const warnUnserved = (router: HttpRouter.HttpRouter) => {
    const warning = Effect.logWarning('the application adds routes, and stdio serves none of them, set --listen to serve them');
    return HttpRouter.HttpRouter.of({ ...router, add: (...route) => Effect.andThen(warning, router.add(...route)), addAll: (routes) => Effect.andThen(warning, router.addAll(routes)) });
};

const serveStdio = Effect.fnUntraced(function* <A, E, R, E2, R2>(application: Layer.Layer<A | Server, E, R>, transport: StdioTransport, ending: Effect.Effect<void, E2, R2> = Effect.never) {
    const ended = yield* Deferred.make<void, E2 | Cause.IllegalArgumentError | PlatformError.PlatformError>();
    const session = Effect.gen(function* () {
        const { implementation, instructions } = yield* Server;
        yield* McpServer.runStdio({ ...implementation, ...transport, instructions: yield* instructions });
    });
    yield* Layer.effectDiscard(session.pipe(Effect.raceFirst(ending), Deferred.into(ended), Effect.forkScoped)).pipe(Layer.provideMerge(application), Layer.updateService(HttpRouter.HttpRouter, warnUnserved), Layer.provideMerge(McpServer.McpServer.layer), HttpRouter.toHttpEffect, Effect.asVoid);
    yield* Deferred.await(ended);
});

const serveHttp = Effect.fnUntraced(function* <A, E, R, E2, R2>(
    application: Layer.Layer<A, E, R>,
    { address, descriptors = [], gracefulShutdownTimeout, ending = Effect.never }: { readonly address: Host.HostPort; readonly descriptors?: readonly Listener[] | undefined; readonly gracefulShutdownTimeout?: Duration.Input | undefined; readonly ending?: Effect.Effect<void, E2, R2> | undefined },
) {
    const [httpServices, ended] = yield* Effect.all([httpPlatformLayer.pipe(Layer.merge(Etag.layerWeak), Layer.build), Deferred.make<void, E2>()]);
    const building = Layer.effectDiscard(ending.pipe(Deferred.into(ended), Effect.forkScoped)).pipe(
        Layer.provideMerge(application),
        Layer.catchCause((cause) => Server.layerUnavailable(cause, { path: '/' })),
        HttpRouter.toHttpEffect,
        Effect.provideContext(httpServices),
    );
    const handler = yield* Deferred.make<Effect.Success<typeof building>>();
    const bindings = yield* Array.match(descriptors, {
        onNonEmpty: (fds) => Effect.succeed(fds),
        onEmpty: () => AddressResolver.AddressResolver.use((resolver) => resolver.resolve(address)).pipe(Effect.map(Array.map((resolved) => ({ host: NetAddress.formatHost(resolved), port: resolved.port }))), Effect.provide(layer.pipe(Layer.provide(dnsLayer)))),
    });
    const servers = Array.map(bindings, (binding) => {
        const server = createServer();
        return 'fd' in binding ? { listen: { fd: binding.fd }, server: server.once('listening', binding.transfer) } : { listen: binding, server };
    });
    const closeIdle = () => servers.filter(({ server }) => !server.listening).forEach(({ server }) => server.closeIdleConnections());
    yield* Effect.acquireRelease(
        Effect.sync(() => subscribe('http.server.response.finish', closeIdle)),
        Function.constant(Effect.sync(() => unsubscribe('http.server.response.finish', closeIdle))),
    );
    yield* Effect.forEach(
        servers,
        Effect.fnUntraced(function* ({ listen, server }: (typeof servers)[number]) {
            const http = yield* make(Function.constant(server), { ...listen, ...(gracefulShutdownTimeout !== undefined && { gracefulShutdownTimeout }) }).pipe(Effect.provideContext(httpServices));
            yield* http.serve(Effect.flatten(Deferred.await(handler)));
            yield* Effect.provideService(HttpServer.logAddress, HttpServer.HttpServer, http);
        }),
        { discard: true },
    );
    yield* Deferred.succeed(handler, yield* building);
    yield* Deferred.await(ended);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    retention: Cli.setting('retention', { base: Flag.String, schema: Schema.DurationFromString, fallback: Server.defaults.retention }, 'How long an idle handle stays'),
    notices: Cli.setting('notices', { base: Flag.Int, schema: Schema.Int.check(Schema.isGreaterThan(0)), fallback: Server.defaults.notices }, 'Notices a handle keeps before the oldest drop'),
    answerWithin: Cli.setting('answer-within', { base: Flag.String, schema: Schema.DurationFromString, fallback: Server.defaults.answerWithin }, 'How long a call runs before it returns early, its result leading a later one'),
};
const CallArguments = {
    tool: Argument.String('tool').pipe(Argument.withDescription('Name listed under TOOLS')),
    parameters: Argument.String('json').pipe(Argument.withSchema(Schema.fromJsonString(Schema.JsonObject)), Argument.withDefault({}), Argument.withDescription('Tool parameters as one JSON object')),
    handle: Flag.optional(Flag.String('handle').pipe(Flag.withDescription('Handle from an earlier result'))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cli };
