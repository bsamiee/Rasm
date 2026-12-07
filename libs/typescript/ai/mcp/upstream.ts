import { createRequire } from 'node:module';
import { Report } from '@rasm/agent-report';
import type { Peer } from '@rasm/rpc/peer';
import { Array, Cause, Context, Data, Duration, Effect, Equal, FiberMap, Function, Match, Option, Predicate, pipe, Queue, RcRef, Record, Ref, Result, Schedule, Schema, Stream, Struct, Tuple } from 'effect';
import { McpClient, McpClientError, McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import type { HttpClient } from 'effect/http';
import { Rpc, RpcClientError, type RpcGroup } from 'effect/rpc';
import { PeerTools } from '#/peer-tools';
import { Server } from '#/server';

// --- [TYPES] ---------------------------------------------------------------------------

interface Filter {
    readonly allow?: readonly (string | RegExp)[];
    readonly deny?: readonly (string | RegExp)[];
}
interface UpstreamEvent {
    readonly name: string;
    readonly target: Option.Option<string>;
    readonly detail: Option.Option<Schema.Json>;
}
type ToolCallInput = Rpc.Payload<Extract<RpcGroup.Rpcs<typeof PeerTools.Rpcs>, { readonly _tag: 'tools/call' }>>;
type ToolPeer<Identity> = Pick<Peer<RpcGroup.Rpcs<typeof PeerTools.Rpcs>, Identity>, 'key' | 'identity' | 'serves'> & {
    readonly client: {
        readonly 'tools/list': (input: undefined) => Effect.Effect<McpSchema.ListToolsResult, { readonly message: string }>;
        readonly 'tools/call': (input: ToolCallInput) => Effect.Effect<McpSchema.CallToolResult, { readonly message: string }>;
    };
};
type Route<P> = (peers: Array.NonEmptyReadonlyArray<P>, given: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<P, McpSchema.InvalidParams>;
type Forward<P> = <B, E, R>(at: string, given: Record.ReadonlyRecord<string, unknown>, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) => Effect.Effect<B, E | McpSchema.InternalError | McpSchema.InvalidParams, R>;
interface Primitive<A, P> {
    readonly items: (source: Upstream<P>) => readonly A[];
    readonly key: (item: A) => string;
    readonly current: () => readonly (readonly [string, Context.Context<never>])[];
    readonly add: (forward: Forward<P>, item: A, annotations: Context.Context<never>) => Effect.Effect<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIENT_INFO = Result.getOrThrow(Schema.decodeUnknownResult(Schema.Struct({ name: Schema.String, version: Schema.String, description: Schema.String }))(createRequire(import.meta.url)('@rasm/mcp/package.json')));
const PROTOCOLS = Array.filter(Server.protocols, (adapter) => adapter.protocolVersion !== McpProtocol.v2024_11_05.protocolVersion);
const URI_TEMPLATE_SEGMENT = /\{(?<operator>[#&+./;?]?)(?<names>[^}]+)\}|[^{]+/gu;
const URI_TEMPLATE_MODIFIER = /\*$|:\d+$/u;
const URI_TEMPLATE_OPERATORS: Record.ReadonlyRecord<string, string> = { '+': '*', '#': '*', '?': '', '&': '' };

// --- [MODELS] --------------------------------------------------------------------------

class Listing extends Schema.Opaque<Listing>()(Schema.Struct({ tools: Schema.Array(McpSchema.Tool), resources: Schema.Array(McpSchema.Resource), templates: Schema.Array(McpSchema.ResourceTemplate), prompts: Schema.Array(McpSchema.Prompt) })) {}

class Upstream<P = unknown> extends Data.Class<
    Listing & {
        readonly peer: P;
        readonly key: string;
        readonly label: string;
        readonly annotations: Context.Context<never>;
        readonly events: Stream.Stream<UpstreamEvent, Error>;
        readonly call: (name: string, given: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<McpSchema.CallToolResult, McpSchema.InternalError | McpSchema.InvalidParams, McpSchema.McpRequestContext>;
        readonly read: (uri: string) => Effect.Effect<McpSchema.ReadResourceResult, McpSchema.InternalError | McpSchema.InvalidParams>;
        readonly get: (name: string, given: Record.ReadonlyRecord<string, string>) => Effect.Effect<McpSchema.GetPromptResult, McpSchema.InternalError | McpSchema.InvalidParams>;
        readonly complete: (payload: Omit<typeof McpSchema.Complete.payloadSchema.Type, 'context'> & { readonly context: (typeof McpSchema.Complete.payloadSchema.Type)['context'] }) => Effect.Effect<McpSchema.CompleteResult, McpSchema.InternalError | McpSchema.InvalidParams>;
    }
> {
    static readonly serve = <const Targets extends Array.NonEmptyReadonlyArray<unknown>, R>(
        sources: { readonly [K in keyof Targets]: Stream.Stream<readonly Upstream<Targets[K]>[], never, R> } & Array.NonEmptyReadonlyArray<Stream.Stream<readonly Upstream<unknown>[], never, R>>,
        { route }: { readonly route: Route<Targets[number]> },
    ) => serveUpstreams<Targets[number], R>(sources, route);
    static readonly fromPeers = <Session extends ToolPeer<unknown>>(
        changes: Stream.Stream<readonly Session[]>,
        options: {
            readonly label: (peer: Session) => string;
            readonly events?: (peer: Session) => Stream.Stream<UpstreamEvent, RpcClientError.RpcClientError | Error>;
        },
    ): Stream.Stream<readonly Upstream<Session['identity']>[]> => {
        const connect = connectPeer(options);
        const update = Effect.fnUntraced(function* (cache: ReadonlyMap<Session, Upstream<Session['identity']>>, peers: readonly Session[]) {
            const [existing, incoming] = Array.partition(peers, (peer) => {
                const source = cache.get(peer);
                return source === undefined ? Result.fail(peer) : Result.succeed(Tuple.make(peer, source));
            });
            const [active, failures] = yield* Effect.partition(incoming, connect, { concurrency: 'unbounded' });
            yield* Effect.forEach(failures, (cause) => Effect.logError('peer: tool listing failed', cause), { discard: true });
            const current: ReadonlyMap<Session, Upstream<Session['identity']>> = new Map([...existing, ...active]);
            const values: readonly Upstream<Session['identity']>[] = current.values().toArray();
            return Tuple.make(current, [values]);
        });
        return Stream.mapAccumEffect(changes, (): ReadonlyMap<Session, Upstream<Session['identity']>> => new Map(), update);
    };
    static readonly fromHttp = <Target, E extends Error, R>(options: {
        readonly peer: Target;
        readonly key: string;
        readonly label: string;
        readonly filters?: { readonly tools?: Filter; readonly resources?: Filter; readonly templates?: Filter; readonly prompts?: Filter };
        readonly prefix?: string;
        readonly endpoint: Effect.Effect<{ readonly url: URL; readonly headers: Readonly<Record<string, string>> }, E, R>;
        readonly presence?: Stream.Stream<boolean, never, R>;
        readonly annotations?: Context.Context<never>;
        readonly onCall?: Effect.Effect<void, never, McpSchema.McpRequestContext>;
        readonly refresh: Duration.Input;
    }): Stream.Stream<readonly Upstream<Target>[], never, R | HttpClient.HttpClient | SecureRandom.SecureRandom> => {
        const { key, endpoint, presence = Stream.succeed(true), refresh } = options;
        const connect = Effect.flatMap(endpoint, (at) =>
            Effect.forEach(PROTOCOLS, connectProtocol(at)).pipe(
                Effect.flip,
                Effect.mapError((failures) => new Cause.UnknownError(failures, `${key}: no MCP protocol answered, ${Array.map(failures, Struct.get('message')).join('; ')}`)),
            ),
        );
        const liveStream = Effect.gen(function* () {
            const [connection, stale, services] = yield* Effect.all([RcRef.make({ acquire: connect, idleTimeToLive: Duration.infinity }), Queue.dropping<void>(1), Effect.context<SecureRandom.SecureRandom>()]);
            const invalidateDisconnected = ({ reason }: McpClientError.McpClientError) => (isDisconnected(reason) ? RcRef.invalidate(connection) : Effect.void);
            const run = <A>(use: (session: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError, SecureRandom.SecureRandom>) =>
                RcRef.get(connection).pipe(
                    Effect.flatMap((session) => Effect.tapError(use(session), invalidateDisconnected)),
                    Effect.scoped,
                    Effect.retry({ times: 1, while: (error) => McpClientError.isMcpClientError(error) && isSessionExpired(error.reason) }),
                    Effect.updateContext((requestContext: Context.Context<never>) => Context.merge(services, requestContext)),
                );
            return Stream.merge(Stream.fromQueue(stale), Stream.fromSchedule(Schedule.spaced(refresh))).pipe(
                Stream.prepend([undefined]),
                Stream.mapEffect(() => run(list).pipe(Effect.sandbox, Effect.result)),
                Stream.changesWith(Result.makeEquivalence(Schema.toEquivalence(Listing), Function.constTrue)),
                Stream.flatMap(
                    Result.match({
                        onFailure: (cause) => Stream.fromEffectDrain(Effect.logWarning(`${key}: no answer, last listing stays`, cause)),
                        onSuccess: (listing) => Effect.logInfo(`${key}: answering`).pipe(Effect.as([buildHttpUpstream(options, run, stale, listing)]), Stream.fromEffect),
                    }),
                ),
            );
        });
        return presence.pipe(
            Stream.changes,
            Stream.switchMap((present) => Stream.prepend(present ? Stream.unwrap(liveStream) : Stream.empty, [Array.empty<Upstream<Target>>()])),
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toCursor = (cursor: string) => ({ cursor });
const list = ({ client, transport }: { readonly client: McpClient.McpClient; readonly transport: McpClient.Transport }) =>
    Effect.all({
        tools: client.listTools(),
        resources: client.listResources(),
        templates:
            client.capabilities.resources === undefined
                ? Effect.succeed([])
                : Stream.runCollect(Stream.paginate({}, (params: { readonly cursor?: string }) => Effect.map(request(transport, McpSchema.ListResourceTemplates, params), ({ resourceTemplates, nextCursor }) => Tuple.make(resourceTemplates, Option.map(Option.fromUndefinedOr(nextCursor), toCursor))))),
        prompts: client.listPrompts(),
    });
const allows = (key: string, { allow, deny = [] }: Filter = {}) => {
    const hits = (pattern: string | RegExp) => (Predicate.isString(pattern) ? pattern === key : pattern.test(key));
    return (allow?.some(hits) ?? true) && !deny.some(hits);
};
const isSessionExpired = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.tag('ClosedError', ({ sessionExpired }) => sessionExpired === true),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === 401 || status === 403 }, Function.constTrue),
    Match.orElse(Function.constFalse),
);
const isDisconnected = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.when(isSessionExpired, Function.constTrue),
    Match.tag('ClosedError', 'TransportError', 'TimeoutError', Function.constTrue),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === 404 || status >= 500 }, Function.constTrue),
    Match.orElse(Function.constFalse),
);
const refuse =
    (fallback: string) =>
    (error: { readonly message: string }): McpSchema.InvalidParams | McpSchema.InternalError =>
        Match.value(error).pipe(
            Match.when(Schema.is(McpSchema.InvalidParams), (invalid) => invalid),
            Match.when(Schema.is(McpSchema.McpError), ({ message }) => McpSchema.InternalError.make({ message })),
            Match.when(McpClientError.isMcpClientError, ({ reason }) =>
                Match.value(reason).pipe(
                    Match.when({ code: McpSchema.INVALID_PARAMS_ERROR_CODE }, ({ description, message }) => McpSchema.InvalidParams.make({ message: description ?? message })),
                    Match.when(isDisconnected, () => McpSchema.InternalError.make({ message: fallback })),
                    Match.orElse(({ message }) => McpSchema.InternalError.make({ message })),
                ),
            ),
            Match.orElse(() => McpSchema.InternalError.make({ message: fallback })),
        );
const compileUriTemplate = (template: string) => {
    const [, parts] = Array.mapAccum(template.matchAll(URI_TEMPLATE_SEGMENT).toArray(), 0, (count, [text, operator = '', names]) =>
        names === undefined ? [count, { path: text.replaceAll(':', '::'), names: [] }] : [count + 1, { path: Option.getOrElse(Record.get(URI_TEMPLATE_OPERATORS, operator), () => `:${count}`), names: Array.map(names.split(','), (name) => name.replace(URI_TEMPLATE_MODIFIER, '')) }],
    );
    return { routerPath: Array.map(parts, Struct.get('path')).join(''), names: Array.flatMap(parts, Struct.get('names')) };
};
const request = Effect.fnUntraced(function* <S extends Schema.Top>(transport: McpClient.Transport, rpc: { readonly _tag: string; readonly successSchema: S }, params: object) {
    const invalid = (cause: unknown) => McpClientError.McpClientError.make({ reason: McpClientError.ValidationError.make({ description: `Invalid MCP ${rpc._tag} payload or result`, cause }) });
    const rpcDef = yield* Effect.fromOption(Option.filter(Option.fromUndefinedOr(transport.protocol.clientRpcs.requests.get(rpc._tag)), Rpc.isRpc), () =>
        McpClientError.McpClientError.make({ reason: McpClientError.UnsupportedError.make({ description: `MCP ${transport.protocol.protocolVersion} declares no ${rpc._tag}` }) }),
    );
    const [codecs, meta] = [transport.protocol.payloadCodecs(rpcDef), { 'io.modelcontextprotocol/protocolVersion': transport.protocol.protocolVersion, 'io.modelcontextprotocol/clientInfo': CLIENT_INFO, 'io.modelcontextprotocol/clientCapabilities': {} }];
    const payload = yield* codecs.decode(Predicate.isTagged(transport.protocol.runtime, 'Stateless') ? { ...params, _meta: meta } : params).pipe(Effect.flatMap(codecs.encode), Effect.filterOrFail(Predicate.isReadonlyObject), Effect.mapError(invalid));
    const response = yield* transport.request({ jsonrpc: '2.0', id: yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()), method: rpc._tag, params: payload });
    return yield* 'error' in response ? McpClientError.McpClientError.make({ reason: McpClientError.ProtocolError.make({ code: response.error.code, data: response.error.data, description: response.error.message }) }) : Effect.mapError(Schema.decodeUnknownEffect(rpc.successSchema)(response.result), invalid);
});
const completionHandler =
    <P>(forward: Forward<P>, at: string, given: Record.ReadonlyRecord<string, unknown>, ref: (typeof McpSchema.Complete.payloadSchema.Type)['ref'], name: string) =>
    (value: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) =>
        Server.orInternalError(forward(at, given, (source) => source.complete({ ref, argument: { name, value }, context })));
const forwardToSource = <P>(route: Route<P>, routes: Ref.Ref<Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Upstream<P>>>>): Forward<P> =>
    Effect.fnUntraced(function* (at, given, use) {
        const rows = yield* Effect.fromOption(Record.get(yield* Ref.get(routes), at), () => McpSchema.InternalError.make({ message: `${at}: no upstream serving, call again after its application launches` }));
        const peers = Array.map(rows, Struct.get('peer'));
        const target = yield* Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(peers)) ? route(peers, given) : Effect.succeed(Array.headNonEmpty(peers));
        const source = yield* Effect.fromOption(
            Array.findFirst(rows, ({ peer }) => Equal.equals(peer, target)),
            () => McpSchema.InvalidParams.make({ message: `${at}: not served by target, served by ${Report.format.list(Array.map(rows, Struct.get('label')))}` }),
        );
        return yield* use(source);
    });
const reconcilePrimitive = <A, P>({ items, key, current, add }: Primitive<A, P>, entries: Ref.Ref<Record.ReadonlyRecord<string, { readonly item: A; readonly annotations: Context.Context<never> }>>, routes: Ref.Ref<Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Upstream<P>>>>, forward: Forward<P>) =>
    Effect.fnUntraced(function* (sources: readonly Upstream<P>[]) {
        const previous = yield* Ref.get(entries);
        const localKeys = new Set(Array.filterMap(current(), ([at, annotations]) => (previous[at]?.annotations === annotations ? Result.failVoid : Result.succeed(at))));
        const [byKey, conflicts] = pipe(
            Array.flatMap(sources, (source) => Array.cartesian([source], items(source))),
            Array.groupBy(([, item]) => key(item)),
            Record.partition((rows, at) => (localKeys.has(at) ? Result.fail(rows) : Result.succeed(rows))),
        );
        yield* Record.isEmptyRecord(conflicts) ? Effect.void : Effect.logError(`${Report.format.list(Record.keys(conflicts))}: unregistered, held by this server`);
        const fresh = Record.filterMap(byKey, ([[source, item]], at) =>
            Record.get(previous, at).pipe(Option.map(Struct.get('item')), Option.contains(item)) ? Result.failVoid : Result.succeed({ item, annotations: Context.merge(source.annotations, Context.make(Server.Visibility, routes.pipe(Ref.get, Effect.map(Record.has(at))))) }),
        );
        yield* Effect.all([Ref.set(routes, Record.map(byKey, Array.map(Tuple.get(0)))), Ref.update(entries, (kept) => ({ ...kept, ...fresh }))]);
        yield* Effect.forEach(Record.values(fresh), ({ item, annotations }) => add(forward, item, annotations), { discard: true });
    });
const register = Effect.fnUntraced(function* <A, P>(route: Route<P>, primitive: Primitive<A, P>) {
    const [entries, routes] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, { readonly item: A; readonly annotations: Context.Context<never> }>>({}), Ref.make<Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Upstream<P>>>>({})]);
    return reconcilePrimitive(primitive, entries, routes, forwardToSource(route, routes));
});
const makePrimitives = <Target>(server: McpServer.McpServer['Service'], route: Route<Target>) =>
    Effect.all([
        register<McpSchema.Tool, Target>(route, {
            items: Struct.get('tools'),
            key: Struct.get('name'),
            current: () => Array.map(server.tools, ({ tool, annotations }) => Tuple.make(tool.name, annotations)),
            add: (forward, tool, annotations) =>
                server.addTool({
                    tool,
                    annotations,
                    handle: (given: Record.ReadonlyRecord<string, unknown>) =>
                        forward(tool.name, given, (source) => source.call(tool.name, given)).pipe(Effect.catchTag('InternalError', ({ message }) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [McpSchema.TextContent.make({ text: message })] })))),
                }),
        }),
        register<McpSchema.Resource, Target>(route, {
            items: Struct.get('resources'),
            key: Struct.get('uri'),
            current: () => Array.map(server.resources, ({ resource, annotations }) => Tuple.make(resource.uri, annotations)),
            add: (forward, resource, annotations) => server.addResource({ resource, annotations, handle: Server.orInternalError(forward(resource.uri, { uri: resource.uri }, (source) => source.read(resource.uri))) }),
        }),
        register<McpSchema.ResourceTemplate, Target>(route, {
            items: Struct.get('templates'),
            key: Struct.get('uriTemplate'),
            current: () => Array.map(server.resourceTemplates, ({ template, annotations }) => Tuple.make(template.uriTemplate, annotations)),
            add: (forward, template, annotations) => {
                const { routerPath, names } = compileUriTemplate(template.uriTemplate);
                return server.addResourceTemplate({
                    template,
                    annotations,
                    routerPath,
                    completions: Record.fromIterableWith(names, (name) => Tuple.make(name, completionHandler(forward, template.uriTemplate, { uri: template.uriTemplate }, { type: 'ref/resource', uri: template.uriTemplate }, name))),
                    handle: (uri) => forward(template.uriTemplate, { uri }, (source) => source.read(uri)),
                });
            },
        }),
        register<McpSchema.Prompt, Target>(route, {
            items: Struct.get('prompts'),
            key: Struct.get('name'),
            current: () => Array.map(server.prompts, ({ prompt, annotations }) => Tuple.make(prompt.name, annotations)),
            add: (forward, prompt, annotations) =>
                server.addPrompt({
                    prompt,
                    annotations,
                    completions: Record.fromIterableWith(prompt.arguments ?? [], ({ name }) => Tuple.make(name, completionHandler(forward, prompt.name, { name: prompt.name }, { type: 'ref/prompt', name: prompt.name }, name))),
                    handle: (given) => forward(prompt.name, given, (source) => source.get(prompt.name, given)),
                }),
        }),
    ]);
const reconcileUpstreams = <Target>(
    reconcilers: readonly ((sources: readonly Upstream<Target>[]) => Effect.Effect<void>)[],
    notifyListChanged: Effect.Effect<void, Error>,
    eventQueue: Queue.Queue<{ readonly label: string; readonly event: Result.Result<UpstreamEvent, Error> }>,
    following: FiberMap.FiberMap<string>,
    activeSources: Ref.Ref<Record.ReadonlyRecord<string, Upstream<Target>>>,
) => {
    const follow = ({ key, label, events: stream }: Upstream<Target>) =>
        stream.pipe(
            Stream.tapError((error) => Effect.logWarning(`${key}: events ended`, error)),
            Stream.result,
            Stream.runForEach((event) => Queue.offer(eventQueue, { label, event })),
        );
    return Effect.fnUntraced(
        function* (current: readonly Upstream<Target>[]) {
            yield* Effect.forEach(reconcilers, Function.apply(current), { discard: true });
            yield* notifyListChanged;
            const now = Record.fromIterableWith(current, (source) => Tuple.make(source.key, source));
            const before = yield* Ref.getAndSet(activeSources, now);
            yield* Effect.forEach(Record.keys(before), (key) => (Record.has(now, key) ? Effect.void : FiberMap.remove(following, key)), { discard: true });
            yield* Effect.forEach(Record.toEntries(now), ([key, source]) => (before[key] === source ? Effect.void : FiberMap.run(following, key, follow(source))), { discard: true });
        },
        Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstream registration failed', cause)),
    );
};
const serveUpstreams = Effect.fnUntraced(function* <Target, R>(sources: Array.NonEmptyReadonlyArray<Stream.Stream<readonly Upstream<Target>[], never, R>>, route: Route<Target>) {
    const [server, { notifyListChanged, events }] = yield* Effect.all([McpServer.McpServer, Server]);
    const reconcilers = yield* makePrimitives(server, route);
    const [eventQueue, following, activeSources] = yield* Effect.all([Queue.unbounded<{ readonly label: string; readonly event: Result.Result<UpstreamEvent, Error> }>(), FiberMap.make<string>(), Ref.make<Record.ReadonlyRecord<string, Upstream<Target>>>({})]);
    const reconcile = reconcileUpstreams(reconcilers, notifyListChanged, eventQueue, following, activeSources);
    yield* Stream.zipLatestAll(...Array.map(sources, Stream.prepend([Array.empty<Upstream<Target>>()]))).pipe(Stream.map(Array.flatten), Stream.runForEach(reconcile), Effect.forkScoped);
    yield* events({
        stream: Stream.fromQueue(eventQueue),
        route: ({ label, event }) =>
            Option.some({
                notice: {
                    push: false,
                    text: Result.match(event, {
                        onSuccess: ({ name, target, detail }) => new Report({ rows: [{ head: [label, name, ...Option.toArray(target)], rows: Option.match(detail, { onNone: Array.empty, onSome: (data) => Report.of(data).rows }) }] }).render(),
                        onFailure: ({ message }) => `${label}: events ended, ${message}`,
                    }),
                },
            }),
    });
});
const connectPeer = <Session extends ToolPeer<unknown>>(options: { readonly label: (peer: Session) => string; readonly events?: (peer: Session) => Stream.Stream<UpstreamEvent, RpcClientError.RpcClientError | Error> }) =>
    Effect.fnUntraced(function* (peer: Session) {
        const peerLabel = options.label(peer);
        const { tools } = yield* peer.serves(PeerTools.Rpcs) ? peer.client['tools/list'](undefined) : Effect.succeed(McpSchema.ListToolsResult.make({ tools: [] }));
        const unsupported = () => McpSchema.InternalError.make({ message: `${peerLabel}: serves tools alone` });
        const events = options.events === undefined ? Stream.empty : options.events(peer).pipe(Stream.catchIf(Schema.is(RpcClientError.RpcClientError), (error) => Stream.fromEffectDrain(Effect.logInfo(`${peer.key}: events ended`, error))));
        return Tuple.make(
            peer,
            new Upstream<Session['identity']>({
                peer: peer.identity,
                key: peer.key,
                label: peerLabel,
                tools,
                resources: [],
                templates: [],
                prompts: [],
                annotations: Context.empty(),
                events,
                call: (name, given) =>
                    Effect.flatMap(McpSchema.McpRequestContext, (requestContext) => peer.client['tools/call']({ name, arguments: given, context: Struct.pick(requestContext, ['clientId', 'protocolVersion', 'clientCapabilities']), _meta: requestContext.requestMetadata })).pipe(
                        Effect.mapError(refuse(`${peerLabel}: disconnected, call again after it reconnects`)),
                    ),
                read: unsupported,
                get: unsupported,
                complete: unsupported,
            }),
        );
    });
const exposeNamed = <A extends { readonly name: string }>(prefix: string, items: readonly A[], filter: Filter | undefined) => Record.fromEntries(Array.filterMap(items, (item) => (allows(item.name, filter) ? Result.succeed(Tuple.make(`${prefix}${item.name}`, item)) : Result.failVoid)));
const connectProtocol = (at: { readonly url: URL; readonly headers: Readonly<Record<string, string>> }) => (protocol: McpProtocol.ProtocolAdapter<McpClient.ProtocolVersion>) =>
    Effect.flip(Effect.all({ client: McpClient.make(CLIENT_INFO), transport: McpClient.Transport }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ ...at, protocol }))));
const buildHttpUpstream = <Target>(
    { peer, key, label, filters = {}, prefix = '', annotations = Context.empty(), onCall }: Pick<Parameters<typeof Upstream.fromHttp<Target, Error, never>>[0], 'peer' | 'key' | 'label' | 'filters' | 'prefix' | 'annotations' | 'onCall'>,
    run: <A>(use: (session: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError, SecureRandom.SecureRandom>) => Effect.Effect<A, McpClientError.McpClientError | Cause.UnknownError | Error>,
    stale: Queue.Queue<void>,
    listing: Listing,
) => {
    const [tools, prompts] = [exposeNamed(prefix, listing.tools, filters.tools), exposeNamed(prefix, listing.prompts, filters.prompts)];
    const mapError = refuse(`${label}: no answer, open it and call again`);
    const lookup = <A>(rows: Record.ReadonlyRecord<string, A>, name: string) => Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: `${name}: not listed by ${label}` }));
    const invokeTool = (tool: McpSchema.Tool, given: Record.ReadonlyRecord<string, unknown>) => {
        const forwarded = run(({ client }) => client.callTool({ tool, arguments: given })).pipe(
            Effect.mapError(mapError),
            Effect.tapErrorTag('InvalidParams', () => Queue.offer(stale, undefined)),
        );
        return onCall === undefined ? forwarded : Effect.andThen(onCall, forwarded);
    };
    return new Upstream<Target>({
        peer,
        key,
        label,
        annotations,
        events: Stream.empty,
        tools: Record.collect(tools, (name, tool) => McpSchema.Tool.make({ ...tool, name })),
        resources: Array.filter(listing.resources, ({ uri }) => allows(uri, filters.resources)),
        templates: Array.filter(listing.templates, ({ uriTemplate }) => allows(uriTemplate, filters.templates)),
        prompts: Record.collect(prompts, (name, prompt) => McpSchema.Prompt.make({ ...prompt, name })),
        call: (name, given) => Effect.flatMap(lookup(tools, name), (tool) => invokeTool(tool, given)),
        read: (uri) => run(({ client }) => client.readResource({ uri })).pipe(Effect.mapError(mapError)),
        get: (name, given) => Effect.flatMap(lookup(prompts, name), (prompt) => run(({ client }) => client.getPrompt({ prompt, arguments: given })).pipe(Effect.mapError(mapError))),
        complete: (payload) => run(({ client, transport }) => (client.capabilities.completions === undefined ? Effect.succeed(McpSchema.CompleteResult.empty) : request(transport, McpSchema.Complete, payload))).pipe(Effect.mapError(mapError)),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Upstream };
