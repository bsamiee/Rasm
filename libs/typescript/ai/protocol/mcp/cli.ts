import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { createServer } from 'node:http';
import { join, parse } from 'node:path';
import process from 'node:process';
import { layer as addressResolver } from '@effect/platform-node/NodeAddressResolver';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer as dns } from '@effect/platform-node/NodeDns';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerHttpServices, make as makeServer } from '@effect/platform-node/NodeHttpServer';
import { Unmatched } from '@rasm/search/unmatched';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Array, Cause, Config, ConfigProvider, Console, Context, Deferred, Duration, Effect, FileSystem, Function, Layer, Match, Option, Record, Schema, Stream, String } from 'effect';
import { McpClient, type McpProtocol, McpSchema, type McpServer } from 'effect/ai';
import { Argument, CliError, CliOutput, Command, Flag, GlobalFlag, type HelpDoc } from 'effect/cli';
import { HttpBody, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse, Mime } from 'effect/http';
import { AddressResolver, Host, NetAddress } from 'effect/net';
import envPaths from 'env-paths';
import { Handles } from '#/server';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const Subscription = Schema.Struct({ method: Schema.Literal('subscriptions/listen') });
const callProtocol = Option.getOrThrow(Array.findFirst(Handles.protocols, (adapter): adapter is Extract<typeof adapter, { readonly runtime: McpProtocol.StatelessRuntimeDescriptor }> => adapter.runtime._tag === 'Stateless'));
const option = <const Name extends string, A>(name: Name, build: (flag: Name, path: readonly string[]) => Flag.Flag<A>, description: string) => GlobalFlag.Setting(name)({ flag: build(name, name.split('-')).pipe(Flag.withDescription(description)) });
const Settings = {
    output: option('output-dir', (flag, path) => Flag.Directory(flag).pipe(Flag.withFallbackConfig(Config.schema(Schema.String, path)), Flag.optional), 'Folder of logs and files per application, platform log and cache folders when absent'),
    state: option('state-dir', (flag, path) => Flag.Directory(flag).pipe(Flag.withFallbackConfig(Config.schema(Schema.String, path)), Flag.optional), 'Folder of state kept across runs, platform data folder when absent'),
    hosts: option(
        'allowed-hosts',
        (flag, path) =>
            Flag.String(flag).pipe(
                Flag.map((value): readonly string[] => (value === '' ? Array.empty<string>() : String.split(value, ','))),
                Flag.withFallbackConfig(Config.Array(Schema.String, path)),
                Flag.withDefault(Array.empty<string>()),
            ),
        'Comma-separated Host headers accepted beyond loopback and the bound address',
    ),
    retention: option('retention', (flag, path) => Flag.String(flag).pipe(Flag.withSchema(Schema.DurationFromString), Flag.withFallbackConfig(Config.schema(Schema.DurationFromString, path)), Flag.withDefault(Duration.hours(1))), 'How long an idle handle stays'),
    limit: option('notices', (flag, path) => Flag.Int(flag).pipe(Flag.withSchema(PositiveInt), Flag.withFallbackConfig(Config.schema(PositiveInt, path)), Flag.withDefault(256)), 'Notices a handle keeps before the oldest drop'),
    budget: option('notice-characters', (flag, path) => Flag.Int(flag).pipe(Flag.withSchema(PositiveInt), Flag.withFallbackConfig(Config.schema(PositiveInt, path)), Flag.withDefault(8000)), 'Characters of notices leading a result, the rest waiting for the next call'),
    within: option('answer-within', (flag, path) => Flag.String(flag).pipe(Flag.withSchema(Schema.DurationFromString), Flag.withFallbackConfig(Config.schema(Schema.DurationFromString, path)), Flag.withDefault(Duration.seconds(50))), 'How long a call runs before it returns early, its result leading a later one'),
};
const CallArguments = {
    tool: Argument.String('tool').pipe(Argument.withDescription('Name listed under TOOLS')),
    given: Argument.String('json').pipe(Argument.withSchema(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Json))), Argument.withDefault({}), Argument.withDescription('Tool parameters as one JSON object')),
    handle: Flag.optional(Flag.String('handle').pipe(Flag.withDescription('Handle from an earlier result'))),
};

// --- [SERVICES] ------------------------------------------------------------------------

class Cli extends Context.Service<Cli, { readonly cache: (owner: string, kind: string) => string; readonly logs: string; readonly state: string }>()('@rasm/mcp/cli') {
    static readonly serve = <E, R, E2, R2, const Declared extends Parameters<typeof Command.withGlobalFlags>[1]>(options: {
        readonly manifest: Pick<Parameters<typeof McpServer.layerHttp>[0], 'version' | 'description' | 'websiteUrl' | 'icons' | 'extensions' | 'cacheHints'> & { readonly identifier: string };
        readonly instructions: readonly string[];
        readonly settings: Declared;
        readonly address: Option.Option<Host.HostPort>;
        readonly descriptors: Option.Option<readonly number[]>;
        readonly gracefulShutdownTimeout: Option.Option<Duration.Duration>;
        readonly provider: ConfigProvider.ConfigProvider;
        readonly app: Layer.Layer<never, E, R>;
        readonly ending: Effect.Effect<never, E2, R2>;
    }) => {
        const {
            manifest: { identifier, ...manifest },
            instructions,
            settings,
            address: declared,
            descriptors,
            gracefulShutdownTimeout,
            provider,
            app,
            ending,
        } = options;
        const name = identifier.slice(identifier.lastIndexOf('.') + 1);
        const listenFlag = Flag.String('listen').pipe(
            Flag.withSchema(Schema.HostPortFromString),
            Flag.withFallbackConfig(Config.schema(Schema.HostPortFromString, 'listen')),
            Flag.optional,
            Flag.map(Option.orElse(() => declared)),
            Flag.withDescription('host:port or [IPv6]:port, every address a host name resolves to, service manager address when absent'),
        );
        const folders = Effect.map(Effect.all([Settings.output, Settings.state]), ([output, state]) => {
            const paths = envPaths(identifier, { suffix: '' });
            return {
                cache: (owner: string, kind: string) => Option.match(output, { onNone: () => join(paths.cache, kind), onSome: (root) => join(root, owner, kind) }),
                logs: Option.match(output, { onNone: () => paths.log, onSome: (root) => join(root, name, 'logs') }),
                state: Option.getOrElse(state, () => paths.data),
            };
        });
        const telemetry = Effect.map(Effect.all([folders, GlobalFlag.LogLevel]), ([{ logs }, level]) => NodeTelemetry.layerFromConfig({ resource: { serviceName: identifier, serviceVersion: manifest.version }, target: 'file', file: join(logs, `${parse(process.execPath).name}.log`), ...Record.getSomes({ level }) }));
        const connect = (bound: Host.HostPort) => McpClient.make({ name, version: manifest.version }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ url: `http://${Host.formatHostPort(bound)}/`, protocol: callProtocol })));
        const call = Command.make(
            'call',
            { ...CallArguments, address: listenFlag },
            Effect.fnUntraced(
                function* ({ tool: wanted, given, handle, address }) {
                    const bound = yield* Effect.fromOption(address, () => new Cause.NoSuchElementError('no server address, set --listen'));
                    const [client, { cache }, files] = yield* Effect.all([connect(bound), folders, FileSystem.FileSystem]);
                    const tool = yield* Unmatched.single(yield* client.listTools(), 'tool', Option.some(wanted), (each) => [each.name]);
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
                    const lines = yield* Effect.forEach(
                        result.content,
                        Match.type<McpSchema.ContentBlock>().pipe(
                            Match.discriminatorsExhaustive('type')({
                                text: ({ text }) => Effect.succeed(text),
                                image: ({ data, mimeType }) => save(data, mimeType),
                                audio: ({ data, mimeType }) => save(data, mimeType),
                                resource: ({ resource }) => (Schema.is(McpSchema.TextResourceContents)(resource) ? Effect.succeed(resource.text) : save(resource.blob, resource.mimeType)),
                                resource_link: ({ uri }) => Effect.succeed(uri),
                            }),
                        ),
                    );
                    const text = lines.join('\n');
                    return yield* result.isError === true ? CliError.UserError.make({ cause: result, userMessage: text }) : Console.log(text);
                },
                Effect.scoped,
                Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
            ),
        ).pipe(Command.withDescription('Calls a tool of the running server, printing binary result blocks as paths of files holding them'));
        const described = Effect.fnUntraced(function* (doc: HelpDoc.HelpDoc) {
            const [, address] = yield* listenFlag.parse({ flags: {}, arguments: [] });
            const offered = yield* address.pipe(
                Effect.fromOption,
                Effect.flatMap(connect),
                Effect.flatMap((client) => client.listTools()),
                Effect.scoped,
                Effect.provide(layerNodeHttpOptions({ keepAlive: true })),
                Effect.option,
            );
            return Option.match(offered, {
                onNone: () => ({ ...doc, description: [doc.description, Option.match(address, { onNone: () => 'No server address, set --listen', onSome: (bound) => `No server at ${Host.formatHostPort(bound)}, start one with ${name}` })].join('\n  ') }),
                onSome: (tools) => {
                    const commands = Array.map(tools, (tool) => ({ name: tool.name, alias: undefined, shortDescription: undefined, description: Array.headNonEmpty(String.split(tool.description ?? '', '\n')) }));
                    return Array.isReadonlyArrayNonEmpty(commands) ? { ...doc, subcommands: [{ group: 'TOOLS', commands }] } : doc;
                },
            });
        });
        const root = (scheme: Effect.Success<ReturnType<typeof Handles.scheme>>) =>
            Command.make(
                scheme,
                { address: listenFlag },
                Effect.fnUntraced(
                    function* ({ address }) {
                        const [{ output, state, hosts, ...transport }, located, resolver, draining] = yield* Effect.all([Effect.all(Settings), folders, AddressResolver.AddressResolver, Deferred.make<void>()]);
                        const exported = Record.getSomes(Record.mapKeys({ [Settings.output.id]: output, [Settings.state.id]: state }, (id) => String.constantCase(`${name}-${id}`)));
                        yield* Effect.sync(() => Object.assign(process.env, exported));
                        const named = { ...manifest, name: scheme };
                        const appLayer = Layer.provide(app, Layer.succeed(Cli)(located));
                        const handler = yield* Option.match(address, {
                            onNone: () => HttpRouter.toHttpEffect(Handles.layerStdio(named, { ...transport, instructions, state: located.state }, appLayer)),
                            onSome: (bound) => HttpRouter.toHttpEffect(Handles.layerHttp(named, { ...transport, instructions, state: located.state, draining, hosts, address: bound }, appLayer)),
                        });
                        const addresses = Option.isNone(descriptors) && Option.isSome(address) ? yield* resolver.resolve(address.value) : [];
                        const listening = Option.match(descriptors, {
                            onSome: Array.map((fd) => ({ fd })),
                            onNone: () => Array.map(addresses, (resolved) => ({ host: NetAddress.formatHost(resolved), port: resolved.port })),
                        });
                        const servers = Array.map(listening, (listen) => ({ listen, server: createServer() }));
                        const closeIdle = () => servers.filter(({ server }) => !server.listening).forEach(({ server }) => server.closeIdleConnections());
                        yield* Effect.acquireRelease(
                            Effect.sync(() => subscribe('http.server.response.finish', closeIdle)),
                            Function.constant(Effect.sync(() => unsubscribe('http.server.response.finish', closeIdle))),
                        );
                        const served = Effect.gen(function* () {
                            const response = yield* handler;
                            const { body } = response;
                            if (body._tag === 'Stream' && (yield* HttpServerRequest.schemaBodyJson(Subscription).pipe(Effect.isSuccess))) {
                                return HttpServerResponse.setBody(response, HttpBody.stream(Stream.interruptWhen(body.stream, Deferred.await(draining)), body.contentType, body.contentLength));
                            }
                            return response;
                        });
                        yield* Effect.forEach(
                            servers,
                            Effect.fnUntraced(function* ({ listen, server }) {
                                const http = yield* makeServer(Function.constant(server), { ...listen, ...Record.getSomes({ gracefulShutdownTimeout }) });
                                yield* http.serve(served);
                                yield* Effect.provideService(HttpServer.logAddress, HttpServer.HttpServer, http);
                            }),
                            { discard: true },
                        );
                        yield* Effect.addFinalizer(() => Effect.asVoid(Deferred.succeed(draining, undefined)));
                        return yield* ending;
                    },
                    Effect.scoped,
                    Effect.provide([Layer.unwrap(telemetry), layerAead, layerSecureRandom, layerHttpServices, Layer.provide(addressResolver, dns)]),
                ),
            );
        return Effect.gen(function* () {
            const [scheme, environment] = yield* Effect.all([Handles.scheme(name), Effect.context<Command.Environment>()]);
            const presenter: CliOutput.Presenter = {
                present: (event) =>
                    event._tag !== 'Version' && Option.contains(Array.last(event.commandPath), call.name)
                        ? described(event.helpDoc).pipe(
                              Effect.orElseSucceed(() => event.helpDoc),
                              Effect.provideContext(environment),
                              Effect.flatMap((helpDoc) => CliOutput.defaultPresenter.present({ ...event, helpDoc })),
                          )
                        : CliOutput.defaultPresenter.present(event),
            };
            return yield* root(scheme).pipe(
                Command.withSubcommands([call]),
                Command.withGlobalFlags([...Object.values(Settings), ...settings]),
                Command.run({ version: manifest.version }),
                Effect.provideService(CliOutput.Formatter, CliOutput.defaultFormatter({ globalFlags: 'summary' })),
                Effect.provideService(CliOutput.Presenter, presenter),
            );
        }).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv().pipe(ConfigProvider.nested(name), ConfigProvider.constantCase, ConfigProvider.orElse(provider), ConfigProvider.orElse(ConfigProvider.fromEnv()))));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Cli };
