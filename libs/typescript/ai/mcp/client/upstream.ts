import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Data, Duration, Effect, Equal, FiberMap, Function, Match, MutableRef, Number, Option, Predicate, pipe, Queue, RcRef, Record, Ref, Result, Schema, Stream, Struct, Tuple } from 'effect';
import { McpClient, McpClientError, McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { type HttpClient, HttpStatus } from 'effect/http';
import { Rpc, RpcClientError, type RpcGroup } from 'effect/rpc';
import { PeerTools } from '#/protocol/peer-tools';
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
type Route<P> = (peers: Array.NonEmptyReadonlyArray<P>, given: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<P, McpSchema.InvalidParams>;
type ToolRoutes<P> = Record.ReadonlyRecord<string, { readonly tool: McpSchema.Tool; readonly sources: Array.NonEmptyReadonlyArray<Upstream<P>> }>;
type Forward<P> = <B, E, R>(at: string, given: Record.ReadonlyRecord<string, unknown>, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) => Effect.Effect<B, E | McpSchema.InternalError | McpSchema.InvalidParams, R>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROTOCOLS = Array.filter(Server.protocols, (adapter) => adapter.protocolVersion !== McpProtocol.v2024_11_05.protocolVersion);
const URI_TEMPLATE_SEGMENT = /\{(?<operator>[#&+.\/;?])?(?<names>[^\{\}]+)\}|[^\{]+/gv;
const URI_TEMPLATE_MODIFIER = /\*$|:\d+$/v;
const URI_TEMPLATE_OPERATORS: Record.ReadonlyRecord<string, string> = { '+': '*', '#': '*', '?': '', '&': '' };

// --- [MODELS] --------------------------------------------------------------------------

class Listing extends Schema.Opaque<Listing>()(Schema.Struct({ tools: Schema.Array(McpSchema.Tool), resources: Schema.Array(McpSchema.Resource), templates: Schema.Array(McpSchema.ResourceTemplate), prompts: Schema.Array(McpSchema.Prompt) })) {}
const equivalentResultListings = Result.makeEquivalence(Schema.toEquivalence(Listing), Function.constTrue);
const equivalentTools = Schema.toEquivalence(Schema.Record(Schema.String, McpSchema.Tool));
const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isMcpError = Schema.is(McpSchema.McpError);
const isRpcError = Schema.is(RpcClientError.RpcClientError);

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
    static readonly fromPeers = <
        Session extends Pick<Peer<RpcGroup.Rpcs<typeof PeerTools.Rpcs>, unknown>, 'key' | 'identity' | 'serves'> & {
            readonly client: {
                readonly 'tools/list': (input: undefined) => Effect.Effect<McpSchema.ListToolsResult, { readonly message: string }>;
                readonly 'tools/call': (input: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof PeerTools.Rpcs>, { readonly _tag: 'tools/call' }>>) => Effect.Effect<McpSchema.CallToolResult, { readonly message: string }>;
            };
        },
    >(
        changes: Stream.Stream<readonly Session[]>,
        options: { readonly label: (peer: Session) => string; readonly events?: (peer: Session) => Stream.Stream<UpstreamEvent, RpcClientError.RpcClientError | Error> },
    ): Stream.Stream<readonly Upstream<Session['identity']>[]> =>
        Stream.mapAccumEffect(
            changes,
            (): ReadonlyMap<Session, Upstream<Session['identity']>> => new Map(),
            Effect.fnUntraced(function* (cache: ReadonlyMap<Session, Upstream<Session['identity']>>, peers: readonly Session[]) {
                const [existing, incoming] = Array.partition(peers, (peer) => {
                    const source = cache.get(peer);
                    return source === undefined ? Result.fail(peer) : Result.succeed(Tuple.make(peer, source));
                });
                const [active, failures] = yield* Effect.partition(
                    incoming,
                    Effect.fnUntraced(function* (peer: Session) {
                        const peerLabel = options.label(peer);
                        const { tools } = yield* peer.serves(PeerTools.Rpcs) ? peer.client['tools/list'](undefined) : Effect.succeed(McpSchema.ListToolsResult.make({ tools: [] }));
                        const unsupported = () => McpSchema.InternalError.make({ message: `${peerLabel}: serves only tools` });
                        const events = options.events === undefined ? Stream.empty : options.events(peer).pipe(Stream.catchIf(isRpcError, (error) => Stream.fromEffectDrain(Effect.logInfo(`${peer.key}: events ended`, error))));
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
                    }),
                    { concurrency: 'unbounded' },
                );
                yield* Effect.forEach(failures, (cause) => Effect.logError('peer: tool listing failed', cause), { discard: true });
                const current: ReadonlyMap<Session, Upstream<Session['identity']>> = new Map([...existing, ...active]);
                const values: readonly Upstream<Session['identity']>[] = current.values().toArray();
                return Tuple.make(current, [values]);
            }),
        );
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
    }): Stream.Stream<readonly Upstream<Target>[], never, R | HttpClient.HttpClient | Server> => {
        const { peer, key, label, filters = {}, prefix = '', annotations = Context.empty(), onCall, endpoint, presence = Stream.succeed(true), refresh } = options;
        const connect = Effect.flatMap(Effect.all([endpoint, Server, Ref.make(0)]), ([at, { implementation }, ids]) =>
            Effect.firstSuccessOf(
                Array.map(PROTOCOLS, (protocol) =>
                    Effect.all({ client: McpClient.make(implementation), transport: McpClient.Transport, implementation: Effect.succeed(implementation), nextId: ids.pipe(Ref.updateAndGet(Number.increment), Effect.succeed) }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ ...at, protocol }))),
                ),
            ),
        );
        const liveStream = Effect.gen(function* () {
            const [connection, stale, services] = yield* Effect.all([RcRef.make({ acquire: connect, idleTimeToLive: Duration.infinity }), Queue.dropping<void>(1), Effect.context<never>()]);
            const once = <A>(use: (session: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError>) =>
                RcRef.get(connection).pipe(
                    Effect.flatMap((session) => Effect.tapError(use(session), ({ reason }) => connection.pipe(RcRef.invalidate, Effect.when(reason.pipe(isDisconnected, Effect.succeed))))),
                    Effect.scoped,
                );
            const run = <A>(use: (session: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError>) =>
                once(use).pipe(
                    Effect.catchIf(
                        (error) => McpClientError.isMcpClientError(error) && isSessionExpired(error.reason),
                        () => once(use),
                    ),
                    Effect.updateContext((requestContext: Context.Context<never>) => Context.merge(services, requestContext)),
                );
            return Stream.merge(Stream.fromQueue(stale), Stream.tick(refresh)).pipe(
                Stream.mapEffect(() => run(list).pipe(Effect.sandbox, Effect.result)),
                Stream.changesWith(equivalentResultListings),
                Stream.flatMap(
                    Result.match({
                        onFailure: (cause) => Stream.fromEffectDrain(Effect.logWarning(`${key}: no answer, last listing stays`, cause)),
                        onSuccess: (listing) => {
                            const tools = exposeNamed(prefix, listing.tools, filters.tools);
                            const prompts = exposeNamed(prefix, listing.prompts, filters.prompts);
                            const mapError = refuse(`${label}: no answer, open it and call again`);
                            const lookup = <A>(rows: Record.ReadonlyRecord<string, A>, name: string) => Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: `${name}: not listed by ${label}` }));
                            return Effect.logInfo(`${key}: answering`).pipe(
                                Effect.as([
                                    new Upstream<Target>({
                                        peer,
                                        key,
                                        label,
                                        annotations,
                                        events: Stream.empty,
                                        tools: Record.collect(tools, (name, tool) => McpSchema.Tool.make({ ...tool, name })),
                                        resources: Array.filter(listing.resources, ({ uri }) => allows(uri, filters.resources)),
                                        templates: Array.filter(listing.templates, ({ uriTemplate }) => allows(uriTemplate, filters.templates)),
                                        prompts: Record.collect(prompts, (name, prompt) => McpSchema.Prompt.make({ ...prompt, name })),
                                        call: (name, given) =>
                                            Effect.flatMap(lookup(tools, name), (tool) => {
                                                const forwarded = run(({ client }) => client.callTool({ tool, arguments: given })).pipe(
                                                    Effect.mapError(mapError),
                                                    Effect.tapErrorTag('InvalidParams', () => Queue.offer(stale, undefined)),
                                                );
                                                return onCall === undefined ? forwarded : Effect.andThen(onCall, forwarded);
                                            }),
                                        read: (uri) => run(({ client }) => client.readResource({ uri })).pipe(Effect.mapError(mapError)),
                                        get: (name, given) => Effect.flatMap(lookup(prompts, name), (prompt) => run(({ client }) => client.getPrompt({ prompt, arguments: given })).pipe(Effect.mapError(mapError))),
                                        complete: (payload) => run((session) => (session.client.capabilities.completions === undefined ? Effect.succeed(McpSchema.CompleteResult.empty) : request(session, McpSchema.Complete, payload))).pipe(Effect.mapError(mapError)),
                                    }),
                                ]),
                                Stream.fromEffect,
                            );
                        },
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

const list = ({ client, ...connection }: { readonly client: McpClient.McpClient; readonly transport: McpClient.Transport; readonly implementation: McpSchema.Implementation; readonly nextId: Effect.Effect<number> }) =>
    Effect.all({
        tools: client.listTools(),
        resources: client.listResources(),
        templates:
            client.capabilities.resources === undefined
                ? Effect.succeed([])
                : Stream.runCollect(
                      Stream.paginate({}, (params: { readonly cursor?: string }) =>
                          Effect.map(request(connection, McpSchema.ListResourceTemplates, params), ({ resourceTemplates, nextCursor }) =>
                              Tuple.make(
                                  resourceTemplates,
                                  Option.map(Option.fromUndefinedOr(nextCursor), (cursor) => ({ cursor })),
                              ),
                          ),
                      ),
                  ),
        prompts: client.listPrompts(),
    });
const allows = (key: string, { allow, deny = [] }: Filter = {}) => {
    const hits = (pattern: string | RegExp) => (Predicate.isString(pattern) ? pattern === key : pattern.test(key));
    return (allow?.some(hits) ?? true) && !deny.some(hits);
};
const isSessionExpired = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.tag('ClosedError', ({ sessionExpired }) => sessionExpired === true),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === HttpStatus.fromLiteral('Unauthorized') || status === HttpStatus.fromLiteral('Forbidden') }, Function.constTrue),
    Match.orElse(Function.constFalse),
);
const isDisconnected = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.when(isSessionExpired, Function.constTrue),
    Match.tag('ClosedError', 'TransportError', 'TimeoutError', Function.constTrue),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === HttpStatus.fromLiteral('NotFound') || status >= HttpStatus.fromLiteral('InternalServerError') }, Function.constTrue),
    Match.orElse(Function.constFalse),
);
const refuse =
    (fallback: string) =>
    (error: { readonly message: string }): McpSchema.InvalidParams | McpSchema.InternalError =>
        Match.value(error).pipe(
            Match.when(isInvalidParams, (invalid) => invalid),
            Match.when(isMcpError, ({ message }) => McpSchema.InternalError.make({ message })),
            Match.when(McpClientError.isMcpClientError, ({ reason }) =>
                Match.value(reason).pipe(
                    Match.when({ code: McpSchema.INVALID_PARAMS_ERROR_CODE }, ({ description, message }) => McpSchema.InvalidParams.make({ message: description ?? message })),
                    Match.when(isDisconnected, () => McpSchema.InternalError.make({ message: fallback })),
                    Match.orElse(({ message }) => McpSchema.InternalError.make({ message })),
                ),
            ),
            Match.orElse(() => McpSchema.InternalError.make({ message: fallback })),
        );
const request = Effect.fnUntraced(function* <S extends Schema.Top>({ transport, implementation, nextId }: { readonly transport: McpClient.Transport; readonly implementation: McpSchema.Implementation; readonly nextId: Effect.Effect<number> }, rpc: { readonly _tag: string; readonly successSchema: S }, params: object) {
    const invalid = (cause: unknown) => McpClientError.McpClientError.make({ reason: McpClientError.ValidationError.make({ description: `Invalid MCP ${rpc._tag} payload or result`, cause }) });
    const rpcDef = yield* Effect.fromOption(Option.filter(Option.fromUndefinedOr(transport.protocol.clientRpcs.requests.get(rpc._tag)), Rpc.isRpc), () =>
        McpClientError.McpClientError.make({ reason: McpClientError.UnsupportedError.make({ description: `MCP ${transport.protocol.protocolVersion} declares no ${rpc._tag}` }) }),
    );
    const codecs = transport.protocol.payloadCodecs(rpcDef);
    const meta = { 'io.modelcontextprotocol/protocolVersion': transport.protocol.protocolVersion, 'io.modelcontextprotocol/clientInfo': implementation, 'io.modelcontextprotocol/clientCapabilities': {} };
    const payload = yield* codecs.decode(Predicate.isTagged(transport.protocol.runtime, 'Stateless') ? { ...params, _meta: meta } : params).pipe(Effect.flatMap(codecs.encode), Effect.filterOrFail(Predicate.isReadonlyObject), Effect.mapError(invalid));
    const response = yield* transport.request({ jsonrpc: '2.0', id: yield* nextId, method: rpc._tag, params: payload });
    return yield* 'error' in response ? McpClientError.McpClientError.make({ reason: McpClientError.ProtocolError.make({ code: response.error.code, data: response.error.data, description: response.error.message }) }) : Effect.mapError(Schema.decodeUnknownEffect(rpc.successSchema)(response.result), invalid);
});
const select = Effect.fnUntraced(function* <P>(route: Route<P>, at: string, rows: Array.NonEmptyReadonlyArray<Upstream<P>>, given: Record.ReadonlyRecord<string, unknown>) {
    const peers = Array.map(rows, Struct.get('peer'));
    const target = yield* Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(peers)) ? route(peers, given) : Effect.succeed(Array.headNonEmpty(peers));
    return yield* Effect.fromOption(
        Array.findFirst(rows, ({ peer }) => Equal.equals(peer, target)),
        () => McpSchema.InvalidParams.make({ message: SearchError.of({ subject: `target serving ${at}`, candidates: Array.map(rows, Struct.get('label')) }).message }),
    );
});
const partitionUpstream = <A, P>(sources: readonly Upstream<P>[], items: (source: Upstream<P>) => readonly A[], key: (item: A) => string, localKeys: ReadonlySet<string>) => {
    const [byKey, conflicts] = pipe(
        Array.flatMap(sources, (source) => Array.cartesian([source], items(source))),
        Array.groupBy(([, item]) => key(item)),
        Record.partition((rows, at) => (localKeys.has(at) ? Result.fail(rows) : Result.succeed(rows))),
    );
    return Array.match(Record.keys(conflicts), { onEmpty: () => Effect.void, onNonEmpty: (held) => Effect.logError('unregistered, held by this server').pipe(Effect.annotateLogs({ conflicts: held })) }).pipe(Effect.as(byKey));
};
const completionHandler =
    <P>(forward: Forward<P>, { at, given, ref, name }: { readonly at: string; readonly given: Record.ReadonlyRecord<string, unknown>; readonly ref: (typeof McpSchema.Complete.payloadSchema.Type)['ref']; readonly name: string }) =>
    (value: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) =>
        Server.orInternalError(forward(at, given, (source) => source.complete({ ref, argument: { name, value }, context })));
const register = Effect.fnUntraced(function* <A, P>(
    route: Route<P>,
    { items, key, current, add }: { readonly items: (source: Upstream<P>) => readonly A[]; readonly key: (item: A) => string; readonly current: () => readonly (readonly [string, Context.Context<never>])[]; readonly add: (forward: Forward<P>, item: A, annotations: Context.Context<never>) => Effect.Effect<void> },
) {
    const [entries, routes] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, { readonly item: A; readonly annotations: Context.Context<never> }>>({}), Ref.make<Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Upstream<P>>>>({})]);
    const forward: Forward<P> = Effect.fnUntraced(function* (at, given, use) {
        const rows = yield* Effect.fromOption(Record.get(yield* Ref.get(routes), at), () => McpSchema.InternalError.make({ message: `${at}: no upstream serving, call again after its application launches` }));
        return yield* use(yield* select(route, at, rows, given));
    });
    return Effect.fnUntraced(function* (sources: readonly Upstream<P>[]) {
        const previous = yield* Ref.get(entries);
        const byKey = yield* partitionUpstream(sources, items, key, new Set(Array.filterMap(current(), ([at, annotations]) => (previous[at]?.annotations === annotations ? Result.failVoid : Result.succeed(at)))));
        const fresh = Record.filterMap(byKey, ([[source, item]], at) =>
            Record.get(previous, at).pipe(Option.map(Struct.get('item')), Option.contains(item)) ? Result.failVoid : Result.succeed({ item, annotations: Context.merge(source.annotations, Context.make(Server.Visibility, routes.pipe(Ref.get, Effect.map(Record.has(at))))) }),
        );
        yield* Effect.all([Ref.set(routes, Record.map(byKey, Array.map(Tuple.get(0)))), Ref.update(entries, (kept) => ({ ...kept, ...fresh }))]);
        yield* Effect.forEach(Record.values(fresh), ({ item, annotations }) => add(forward, item, annotations), { discard: true });
    });
});
const serveUpstreams = Effect.fnUntraced(function* <Target, R>(sources: Array.NonEmptyReadonlyArray<Stream.Stream<readonly Upstream<Target>[], never, R>>, route: Route<Target>) {
    const [server, { notifyListChanged, events }] = yield* Effect.all([McpServer.McpServer, Server]);
    const toolRoutes = MutableRef.make<ToolRoutes<Target>>({});
    yield* server.addToolSource({
        owns: (name) => toolRoutes.pipe(MutableRef.get, Record.has(name)),
        list: Effect.suspend(() =>
            toolRoutes.pipe(
                MutableRef.get,
                Record.values,
                Effect.filter(({ sources: held }) => Effect.findFirst(held, ({ annotations }) => Context.get(annotations, Server.Visibility)).pipe(Effect.map(Option.isSome))),
            ),
        ).pipe(Effect.map(Array.map(Struct.get('tool'))), Server.orInternalError),
        call: (name, given) =>
            toolRoutes.pipe(
                MutableRef.get,
                Record.get(name),
                Effect.fromOption,
                Effect.flatMap(({ sources: held }) => Effect.filter(held, ({ annotations }) => Context.get(annotations, Server.Visibility)).pipe(Server.orInternalError)),
                Effect.filterOrFail(Array.isArrayNonEmpty),
                Effect.flatMap((visible) => select(route, name, visible, given)),
                Effect.flatMap((source) => source.call(name, given)),
                Effect.catchTag('InternalError', ({ message }) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [McpSchema.TextContent.make({ text: message })] }))),
            ),
    });
    const reconcilers = yield* Effect.all([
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
                const [, parts] = Array.mapAccum(template.uriTemplate.matchAll(URI_TEMPLATE_SEGMENT).toArray(), 0, (count, [text, operator = '', names]) =>
                    names === undefined ? [count, { path: text.replaceAll(':', '::'), names: [] }] : [count + 1, { path: Option.getOrElse(Record.get(URI_TEMPLATE_OPERATORS, operator), () => `:${count}`), names: Array.map(names.split(','), (name) => name.replace(URI_TEMPLATE_MODIFIER, '')) }],
                );
                return server.addResourceTemplate({
                    template,
                    annotations,
                    routerPath: Array.map(parts, Struct.get('path')).join(''),
                    completions: Record.fromIterableWith(Array.flatMap(parts, Struct.get('names')), (name) => Tuple.make(name, completionHandler(forward, { at: template.uriTemplate, given: { uri: template.uriTemplate }, ref: { type: 'ref/resource', uri: template.uriTemplate }, name }))),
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
                    completions: Record.fromIterableWith(prompt.arguments ?? [], ({ name }) => Tuple.make(name, completionHandler(forward, { at: prompt.name, given: { name: prompt.name }, ref: { type: 'ref/prompt', name: prompt.name }, name }))),
                    handle: (given) => forward(prompt.name, given, (source) => source.get(prompt.name, given)),
                }),
        }),
    ]);
    const [eventQueue, following, activeSources] = yield* Effect.all([Queue.unbounded<{ readonly label: string; readonly event: Result.Result<UpstreamEvent, Error> }>(), FiberMap.make<string>(), Ref.make<Record.ReadonlyRecord<string, Upstream<Target>>>({})]);
    yield* Stream.zipLatestAll(...Array.map(sources, Stream.prepend([Array.empty<Upstream<Target>>()]))).pipe(
        Stream.map(Array.flatten),
        Stream.runForEach(
            Effect.fnUntraced(
                function* (current: readonly Upstream<Target>[]) {
                    const nextTools: ToolRoutes<Target> = Record.map(yield* partitionUpstream(current, Struct.get('tools'), Struct.get('name'), new Set(Array.map(server.tools, ({ tool }) => tool.name))), (rows) => ({ tool: Array.headNonEmpty(rows)[1], sources: Array.map(rows, Tuple.get(0)) }));
                    yield* equivalentTools(toolRoutes.pipe(MutableRef.getAndSet(nextTools), Record.map(Struct.get('tool'))), Record.map(nextTools, Struct.get('tool'))) ? Effect.void : server.notifications['notifications/tools/list_changed']({});
                    yield* Effect.forEach(reconcilers, Function.apply(current), { discard: true });
                    yield* notifyListChanged;
                    const now = Record.fromIterableWith(current, (source) => Tuple.make(source.key, source));
                    const before = yield* Ref.getAndSet(activeSources, now);
                    yield* Effect.forEach(Record.keys(Record.filter(before, (_, key) => !Record.has(now, key))), (key) => FiberMap.remove(following, key), { discard: true });
                    yield* Effect.forEach(
                        Record.toEntries(Record.filter(now, (source, key) => before[key] !== source)),
                        ([key, source]) =>
                            FiberMap.run(
                                following,
                                key,
                                source.events.pipe(
                                    Stream.tapError((error) => Effect.logWarning(`${key}: events ended`, error)),
                                    Stream.result,
                                    Stream.runForEach((event) => Queue.offer(eventQueue, { label: source.label, event })),
                                ),
                            ),
                        { discard: true },
                    );
                },
                Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstream registration failed', cause)),
            ),
        ),
        Effect.forkScoped,
    );
    yield* events({
        stream: Stream.fromQueue(eventQueue),
        route: ({ label, event }) => Option.some({ notice: { event: { upstream: label, ...Result.match(event, { onSuccess: ({ name, target, detail }) => ({ event: name, ...Record.getSomes({ target, detail }) }), onFailure: ({ message }) => ({ events: 'ended', failure: message }) }) } } }),
    });
});
const exposeNamed = <A extends { readonly name: string }>(prefix: string, items: readonly A[], filter: Filter | undefined) => Record.fromEntries(Array.filterMap(items, (item) => (allows(item.name, filter) ? Result.succeed(Tuple.make(`${prefix}${item.name}`, item)) : Result.failVoid)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Upstream };
