import { Array, Cause, Context, Data, Duration, Effect, Exit, FiberMap, Function, Iterable, Layer, Match, MutableRef, Number, Option, Predicate, pipe, Queue, RcRef, Record, Ref, Result, Schema, Scope, Stream, Struct, Tuple } from 'effect';
import { McpClient, McpClientError, McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { type HttpClient, HttpStatus } from 'effect/http';
import { ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { Rpc, RpcClientError, type RpcGroup } from 'effect/rpc';
import { Annotations } from '#/annotations';
import { PeerTools } from '#/peer-tools';
import { Server } from '#/server';

// --- [VALUES] --------------------------------------------------------------------------

const PROTOCOLS = Array.filter(Server.protocols, (adapter): adapter is McpClient.Transport['protocol'] => adapter.protocolVersion !== McpProtocol.v2024_11_05.protocolVersion);
const URI_TEMPLATE_MODIFIER = /\*$|:\d+$/v;
const URI_TEMPLATE_OPERATORS: Record.ReadonlyRecord<string, string> = { '+': '*', '#': '*', '?': '', '&': '' };
const URI_TEMPLATE_SEGMENT = /\{(?<operator>[#&+.\/;?])?(?<names>[^\{\}]+)\}|[^\{]+/gv;

// --- [TYPES] ---------------------------------------------------------------------------

interface Filter {
    readonly allow?: readonly (string | RegExp)[] | undefined;
    readonly deny?: readonly (string | RegExp)[] | undefined;
}
interface SourceOptions<R> {
    readonly label?: string | undefined;
    readonly prefix?: string | undefined;
    readonly filters?: { readonly tools?: Filter; readonly resources?: Filter; readonly resourceTemplates?: Filter; readonly prompts?: Filter } | undefined;
    readonly annotations?: Context.Context<never> | undefined;
    readonly presence?: Stream.Stream<boolean, never, R> | undefined;
    readonly onCall?: Effect.Effect<void, never, McpSchema.McpRequestContext> | undefined;
    readonly refreshInterval?: Duration.Input | undefined;
}
interface Session {
    readonly key: string;
    readonly identity: unknown;
    readonly serves: <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) => boolean;
    readonly client: {
        readonly 'tools/list': (input: undefined) => Effect.Effect<McpSchema.ListToolsResult, { readonly message: string }>;
        readonly 'tools/call': (input: Rpc.Payload<Extract<RpcGroup.Rpcs<typeof PeerTools>, { readonly _tag: 'tools/call' }>>) => Effect.Effect<McpSchema.CallToolResult, { readonly message: string }>;
    };
}
type HttpOptions<E, R> = SourceOptions<R> & ({ readonly endpoint: URL; readonly key?: string | undefined } | { readonly endpoint: Effect.Effect<{ readonly url: URL; readonly headers?: Readonly<Record<string, string>> | undefined }, E, R>; readonly key: string });
type StdioOptions<R> = SourceOptions<R> & { readonly command: ChildProcess.Command; readonly key?: string | undefined };
type Offers<P, R> = Stream.Stream<readonly Upstream<P>[], never, R>;
type OfferedBy<Sources> = Sources extends readonly (infer Source)[] ? Source : Sources;
type Given = Record.ReadonlyRecord<string, unknown>;
type Refused = McpSchema.InternalError | McpSchema.InvalidParams;
type Route<P> = (offers: Array.NonEmptyReadonlyArray<Upstream<P>>, args: Given) => Effect.Effect<Upstream<P>, McpSchema.InvalidParams>;
type ToolRoutes<P> = Record.ReadonlyRecord<string, { readonly tool: McpSchema.Tool; readonly sources: Array.NonEmptyReadonlyArray<Upstream<P>> }>;
type Forward<P> = <B, E, R>(at: string, args: Given, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) => Effect.Effect<B, E | Refused, R>;

const Event = Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) });
const Listing = Schema.Struct({ tools: Schema.Array(McpSchema.Tool), resources: Schema.Array(McpSchema.Resource), resourceTemplates: Schema.Array(McpSchema.ResourceTemplate), prompts: Schema.Array(McpSchema.Prompt) });

class Upstream<P = unknown> extends Data.Class<
    typeof Listing.Type & {
        readonly peer: P;
        readonly key: string;
        readonly label: string;
        readonly annotations: Context.Context<never>;
        readonly events: Stream.Stream<typeof Event.Type, Error>;
        readonly callTool: (name: string, args: Given) => Effect.Effect<McpSchema.CallToolResult, Refused, McpSchema.McpRequestContext>;
        readonly readResource: (uri: string) => Effect.Effect<McpSchema.ReadResourceResult, Refused>;
        readonly getPrompt: (name: string, args: Record.ReadonlyRecord<string, string>) => Effect.Effect<McpSchema.GetPromptResult, Refused>;
        readonly complete: (payload: Pick<typeof McpSchema.Complete.payloadSchema.Type, 'ref' | 'argument'> & { readonly context: (typeof McpSchema.Complete.payloadSchema.Type)['context'] }) => Effect.Effect<McpSchema.CompleteResult, Refused>;
    }
> {
    static readonly Event = Event;

    static layer<const Sources extends Offers<unknown, unknown> | Array.NonEmptyReadonlyArray<Offers<unknown, unknown>>>(
        sources: Sources,
        options?: { readonly route?: Route<Stream.Success<OfferedBy<Sources>>[number]['peer']> | undefined },
    ): Layer.Layer<never, never, McpServer.McpServer | Server | Stream.Services<OfferedBy<Sources>>>;
    static layer<Target, R>(sources: Offers<Target, R> | Array.NonEmptyReadonlyArray<Offers<Target, R>>, { route = Function.flow(Array.headNonEmpty, Effect.succeed) }: { readonly route?: Route<Target> | undefined } = {}): Layer.Layer<never, never, McpServer.McpServer | Server | R> {
        return Layer.effectDiscard(serveUpstreams(Array.ensure(sources), route));
    }

    static http<const Target, E extends Error = never, R = never>(options: HttpOptions<E, R> & { readonly peer: Target }): Offers<Target, R | HttpClient.HttpClient | Server>;
    static http<E extends Error = never, R = never>(options: HttpOptions<E, R>): Offers<undefined, R | HttpClient.HttpClient | Server>;
    static http<Target, E extends Error, R>({ endpoint, ...options }: HttpOptions<E, R> & { readonly peer: Target }): Offers<Target, R | HttpClient.HttpClient | Server> {
        const address = Effect.isEffect(endpoint) ? undefined : endpoint;
        const { key = address?.href ?? '', label = address?.host ?? key } = options;
        return connect(
            { ...options, key, label },
            Effect.map(Effect.isEffect(endpoint) ? endpoint : Effect.succeed({ url: endpoint }), (at) => (protocol: McpClient.Transport['protocol']) => McpClient.http({ ...at, protocol })),
        );
    }

    static stdio<const Target, R = never>(options: StdioOptions<R> & { readonly peer: Target }): Offers<Target, R | ChildProcessSpawner.ChildProcessSpawner | Server>;
    static stdio<R = never>(options: StdioOptions<R>): Offers<undefined, R | ChildProcessSpawner.ChildProcessSpawner | Server>;
    static stdio<Target, R>({ command, ...options }: StdioOptions<R> & { readonly peer: Target }): Offers<Target, R | ChildProcessSpawner.ChildProcessSpawner | Server> {
        const { key = displayCommand(command), label = key } = options;
        return connect(
            { ...options, key, label },
            Effect.succeed((protocol: McpClient.Transport['protocol']) => McpClient.stdio({ command, protocol })),
        );
    }

    static readonly peers = <S extends Session, R>(
        changes: Stream.Stream<readonly S[], never, R>,
        { label = Struct.get('key'), events = () => Stream.empty }: { readonly label?: ((session: S) => string) | undefined; readonly events?: ((session: S) => Stream.Stream<typeof Event.Type, RpcClientError.RpcClientError | Error>) | undefined } = {},
    ): Stream.Stream<readonly Upstream<S['identity']>[], never, R> =>
        Stream.mapAccumEffect(
            changes,
            (): ReadonlyMap<S, Upstream<S['identity']>> => new Map(),
            Effect.fnUntraced(function* (cache, sessions) {
                const [held, incoming] = Array.partition(sessions, (session) => Result.fromNullishOr(cache.get(session), () => session).pipe(Result.map((source) => Tuple.make(session, source))));
                const [joined, failures] = yield* Effect.partition(incoming, (session) => Effect.map(offerOf(session, label(session), events(session)), (source) => Tuple.make(session, source)), { concurrency: 'unbounded' });
                yield* Effect.forEach(failures, (cause) => Effect.logError('peer left out, its tools could not be listed', cause), { discard: true });
                const current = new Map([...held, ...joined]);
                return Tuple.make(current, [current.values().toArray()]);
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const equivalentResultListings = Result.makeEquivalence(Schema.toEquivalence(Listing), Function.constTrue);
const equivalentTools = Schema.toEquivalence(Schema.Record(Schema.String, McpSchema.Tool));
const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isMcpError = Schema.is(McpSchema.McpError);
const isRpcError = Schema.is(RpcClientError.RpcClientError);
const orInternalError = Effect.mapError(({ message }: Error) => McpSchema.InternalError.make({ message }));

// --- [FILTERS]

const allows = (key: string, { allow, deny = [] }: Filter = {}) => {
    const hits = (pattern: string | RegExp) => (Predicate.isString(pattern) ? pattern === key : key.search(pattern) >= 0);
    return (allow?.some(hits) ?? true) && !deny.some(hits);
};

const exposeNamed = <A extends { readonly name: string }>(prefix: string, items: readonly A[], filter: Filter | undefined) => Record.fromEntries(Array.filterMap(items, (item) => (allows(item.name, filter) ? Result.succeed(Tuple.make(`${prefix}${item.name}`, item)) : Result.failVoid)));

// --- [SESSIONS]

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
const toProtocolError = (fallback: string) =>
    Match.type<{ readonly message: string }>().pipe(
        Match.when(isInvalidParams, Function.identity<McpSchema.InvalidParams>),
        Match.when(isMcpError, ({ message }) => McpSchema.InternalError.make({ message })),
        Match.when(McpClientError.isMcpClientError, ({ reason }) =>
            'code' in reason && reason.code === McpSchema.INVALID_PARAMS_ERROR_CODE ? McpSchema.InvalidParams.make({ message: reason.description ?? reason.message }) : McpSchema.InternalError.make({ message: isDisconnected(reason) ? fallback : reason.message }),
        ),
        Match.orElse(() => McpSchema.InternalError.make({ message: fallback })),
    );

const list = ({ client, ...connection }: { readonly client: McpClient.McpClient; readonly transport: McpClient.Transport; readonly implementation: McpSchema.Implementation; readonly nextId: Effect.Effect<string> }) =>
    Effect.all({
        tools: client.listTools(),
        resources: client.listResources(),
        resourceTemplates:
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

const request = Effect.fnUntraced(function* <S extends Schema.Top>({ transport, implementation, nextId }: { readonly transport: McpClient.Transport; readonly implementation: McpSchema.Implementation; readonly nextId: Effect.Effect<string> }, rpc: { readonly _tag: string; readonly successSchema: S }, params: object) {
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

// --- [SOURCES]

const offerOf = <S extends Session>(session: S, label: string, events: Stream.Stream<typeof Event.Type, RpcClientError.RpcClientError | Error>) =>
    Effect.map(session.serves(PeerTools) ? session.client['tools/list'](undefined) : Effect.succeed({ tools: [] }), ({ tools }) => {
        const { key, identity, client } = session;
        const unsupported = () => McpSchema.InternalError.make({ message: `${label}: serves only tools` });
        return new Upstream<S['identity']>({
            peer: identity,
            key,
            label,
            tools,
            resources: [],
            resourceTemplates: [],
            prompts: [],
            annotations: Context.empty(),
            events: Stream.catchIf(events, isRpcError, (error) => Stream.fromEffectDrain(Effect.logInfo(`${key}: events ended`, error))),
            callTool: (name, args) =>
                Effect.flatMap(McpSchema.McpRequestContext, (context) => client['tools/call']({ name, arguments: args, context: Struct.pick(context, ['clientId', 'protocolVersion', 'clientCapabilities']), _meta: context.requestMetadata })).pipe(
                    Effect.mapError(toProtocolError(`${label}: disconnected, call again after it reconnects`)),
                ),
            readResource: unsupported,
            getPrompt: unsupported,
            complete: unsupported,
        });
    });

const displayCommand = (command: ChildProcess.Command): string => (ChildProcess.isStandardCommand(command) ? CommandLine.display([command.command, ...command.args]) : [command.left, command.right].map(displayCommand).join(' | '));

const connect = <Target, E extends Error, R, RT>(
    { peer, key, label, filters = {}, prefix = '', annotations = Context.empty(), onCall, presence = Stream.succeed(true), refreshInterval = '30 seconds' }: SourceOptions<R> & { readonly peer: Target; readonly key: string; readonly label: string },
    transports: Effect.Effect<(protocol: McpClient.Transport['protocol']) => Effect.Effect<McpClient.Transport, McpClientError.McpClientError, RT>, E, R>,
): Offers<Target, R | Exclude<RT, Scope.Scope> | Server> => {
    const open = Effect.flatMap(Effect.all([transports, Server, Ref.make(0)]), ([transportOf, { implementation }, ids]) =>
        Effect.firstSuccessOf(
            Array.map(
                PROTOCOLS,
                Effect.fnUntraced(function* (protocol) {
                    const attempt = yield* Effect.flatMap(Effect.scope, (scope) => Scope.fork(scope));
                    const nextId = ids.pipe(
                        Ref.updateAndGet(Number.increment),
                        Effect.map((count) => `upstream-${count}`),
                    );
                    return yield* Effect.all({ client: McpClient.make(implementation), transport: McpClient.Transport, implementation: Effect.succeed(implementation), nextId: Effect.succeed(nextId) }).pipe(
                        Effect.provideServiceEffect(McpClient.Transport, transportOf(protocol)),
                        Scope.provide(attempt),
                        Effect.onError((cause) => Scope.close(attempt, Exit.failCause(cause))),
                    );
                }),
            ),
        ),
    );
    const live = Effect.gen(function* () {
        const [connection, stale, services, scope] = yield* Effect.all([RcRef.make({ acquire: open, idleTimeToLive: Duration.infinity }), Queue.dropping<void>(1), Effect.context<never>(), Effect.scope]);
        const run = <A>(use: (session: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError>) =>
            RcRef.get(connection).pipe(
                Effect.flatMap((session) => Effect.tapError(use(session), ({ reason }) => (isDisconnected(reason) ? RcRef.invalidate(connection) : Effect.void))),
                Effect.scoped,
                Effect.retry({ times: 1, while: (error) => McpClientError.isMcpClientError(error) && isSessionExpired(error.reason) }),
                Effect.updateContext((current: Context.Context<never>) => Context.merge(services, current)),
            );
        const answer = Effect.mapError(toProtocolError(`${label}: no answer, open it and call again`));
        const offer = (listing: typeof Listing.Type) => {
            const tools = exposeNamed(prefix, listing.tools, filters.tools);
            const prompts = exposeNamed(prefix, listing.prompts, filters.prompts);
            const meta = Annotations.meta(annotations);
            const lookup = <A>(rows: Record.ReadonlyRecord<string, A>, name: string) => Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: `${name}: not listed by ${label}` }));
            return new Upstream<Target>({
                peer,
                key,
                label,
                annotations,
                events: Stream.empty,
                tools: Record.collect(tools, (name, tool) => McpSchema.Tool.make({ ...tool, name, ...(!Record.isEmptyReadonlyRecord(meta) && { _meta: { ...tool._meta, ...meta } }) })),
                resources: listing.resources.filter(({ uri }) => allows(uri, filters.resources)),
                resourceTemplates: listing.resourceTemplates.filter(({ uriTemplate }) => allows(uriTemplate, filters.resourceTemplates)),
                prompts: Record.collect(prompts, (name, prompt) => McpSchema.Prompt.make({ ...prompt, name })),
                callTool: (name, args) =>
                    lookup(tools, name).pipe(
                        Effect.tap(() => onCall ?? Effect.void),
                        Effect.flatMap((tool) =>
                            run(({ client }) => client.callTool({ tool, arguments: args })).pipe(
                                answer,
                                Effect.tapErrorTag('InvalidParams', () => Queue.offer(stale, undefined)),
                            ),
                        ),
                    ),
                readResource: (uri) => run(({ client }) => client.readResource({ uri })).pipe(answer),
                getPrompt: (name, args) => Effect.flatMap(lookup(prompts, name), (prompt) => run(({ client }) => client.getPrompt({ prompt, arguments: args })).pipe(answer)),
                complete: (payload) => run((session) => (session.client.capabilities.completions === undefined ? Effect.succeed(McpSchema.CompleteResult.empty) : request(session, McpSchema.Complete, payload))).pipe(answer),
            });
        };
        return Stream.merge(Stream.fromQueue(stale), Stream.tick(refreshInterval)).pipe(
            Stream.mapEffect(() => run(list).pipe(Effect.sandbox, Effect.result)),
            Stream.changesWith(equivalentResultListings),
            Stream.tap(Result.match({ onFailure: (cause) => (scope.state._tag === 'Closed' ? Effect.void : Effect.logWarning(`${key}: no answer, last listing stays`, cause)), onSuccess: () => Effect.logDebug(`${key}: answering`) })),
            Stream.filterMap(Result.map((listing) => [offer(listing)])),
        );
    });
    return presence.pipe(
        Stream.changes,
        Stream.switchMap((present) => Stream.prepend(present ? Stream.unwrap(live) : Stream.empty, [Array.empty<Upstream<Target>>()])),
    );
};

// --- [ROUTING]

const select = <P>(route: Route<P>, offers: Array.NonEmptyReadonlyArray<Upstream<P>>, args: Given) => (Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(offers)) ? route(offers, args) : Effect.succeed(Array.headNonEmpty(offers)));

const partitionUpstream = <A, P>(sources: readonly Upstream<P>[], items: (source: Upstream<P>) => readonly A[], key: (item: A) => string, { localKeys, reported }: { readonly localKeys: ReadonlySet<string>; readonly reported: Ref.Ref<readonly string[]> }) => {
    const [byKey, conflicts] = pipe(
        Array.flatMap(sources, (source) => Array.cartesian([source], items(source))),
        Array.groupBy(([, item]) => key(item)),
        Record.partition((rows, at) => (localKeys.has(at) ? Result.fail(rows) : Result.succeed(rows))),
    );
    return Ref.getAndSet(reported, Record.keys(conflicts)).pipe(
        Effect.map((before) => Array.difference(Record.keys(conflicts), before)),
        Effect.flatMap(Array.match({ onEmpty: () => Effect.void, onNonEmpty: (fresh) => Effect.annotateLogs(Effect.logError('unregistered, held by this server'), { conflicts: fresh }) })),
        Effect.as(byKey),
    );
};

const completions = <P>(forward: Forward<P>, ref: (typeof McpSchema.Complete.payloadSchema.Type)['ref'], names: Iterable<string>) => {
    const at = 'uri' in ref ? ref.uri : ref.name;
    const args = Struct.omit(ref, ['type']);
    return Record.fromIterableWith(names, (name) => Tuple.make(name, (value: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) => orInternalError(forward(at, args, (source) => source.complete({ ref, argument: { name, value }, context })))));
};
const register = Effect.fnUntraced(function* <A, P>(
    route: Route<P>,
    { items, key, current, add }: { readonly items: (source: Upstream<P>) => readonly A[]; readonly key: (item: A) => string; readonly current: () => readonly (readonly [string, Context.Context<never>])[]; readonly add: (forward: Forward<P>, item: A, annotations: Context.Context<never>) => Effect.Effect<void> },
) {
    const reported = yield* Ref.make<readonly string[]>([]);
    const state = yield* Ref.make({ entries: Record.empty<string, { readonly item: A; readonly annotations: Context.Context<never> }>(), routes: Record.empty<string, Array.NonEmptyReadonlyArray<Upstream<P>>>() });
    const routes = state.pipe(Ref.get, Effect.map(Struct.get('routes')));
    const forward: Forward<P> = Effect.fnUntraced(function* (at, args, use) {
        const rows = yield* Effect.fromOption(Record.get(yield* routes, at), () => McpSchema.InternalError.make({ message: `${at}: no upstream serving, call again after its application launches` }));
        return yield* use(yield* select(route, rows, args));
    });
    return Effect.fnUntraced(function* (sources: readonly Upstream<P>[]) {
        const { entries } = yield* Ref.get(state);
        const localKeys = new Set(Array.filterMap(current(), ([at, annotations]) => (entries[at]?.annotations === annotations ? Result.failVoid : Result.succeed(at))));
        const byKey = yield* partitionUpstream(sources, items, key, { localKeys, reported });
        const fresh = Record.filterMap(byKey, ([[source, item]], at) =>
            Record.get(entries, at).pipe(Option.map(Struct.get('item')), Option.contains(item)) ? Result.failVoid : Result.succeed({ item, annotations: Context.merge(source.annotations, Context.make(Annotations.Visibility, routes.pipe(Effect.map(Record.has(at))))) }),
        );
        yield* Ref.set(state, { routes: Record.map(byKey, Array.map(Tuple.get(0))), entries: { ...entries, ...fresh } });
        yield* Effect.forEach(Record.values(fresh), ({ item, annotations }) => add(forward, item, annotations), { discard: true });
    });
});
const serveUpstreams = Effect.fnUntraced(function* <Target, R>(sources: readonly Stream.Stream<readonly Upstream<Target>[], never, R>[], route: Route<Target>) {
    const [server, { notifyListChanged, deliver }] = yield* Effect.all([McpServer.McpServer, Server]);
    const toolRoutes = MutableRef.make<ToolRoutes<Target>>({});
    yield* server.addToolSource({
        owns: (name) => toolRoutes.pipe(MutableRef.get, Record.has(name)),
        list: Effect.suspend(() =>
            toolRoutes.pipe(
                MutableRef.get,
                Record.values,
                Effect.filter(({ sources: held }) => Effect.findFirst(held, ({ annotations }) => Context.get(annotations, Annotations.Visibility)).pipe(Effect.map(Option.isSome))),
            ),
        ).pipe(Effect.map(Array.map(Struct.get('tool'))), orInternalError),
        call: (name, args) =>
            toolRoutes.pipe(
                MutableRef.get,
                Record.get(name),
                Effect.fromOption,
                Effect.flatMap(({ sources: held }) => Effect.filter(held, ({ annotations }) => Context.get(annotations, Annotations.Visibility)).pipe(orInternalError)),
                Effect.filterOrFail(Array.isArrayNonEmpty),
                Effect.flatMap((visible) => select(route, visible, args)),
                Effect.flatMap((source) => source.callTool(name, args)),
            ),
    });
    const reconcilers = yield* Effect.all([
        register<McpSchema.Resource, Target>(route, {
            items: Struct.get('resources'),
            key: Struct.get('uri'),
            current: () => Array.map(server.resources, ({ resource, annotations }) => Tuple.make(resource.uri, annotations)),
            add: (forward, resource, annotations) => server.addResource({ resource, annotations, handle: orInternalError(forward(resource.uri, { uri: resource.uri }, (source) => source.readResource(resource.uri))) }),
        }),
        register<McpSchema.ResourceTemplate, Target>(route, {
            items: Struct.get('resourceTemplates'),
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
                    completions: completions(forward, { type: 'ref/resource', uri: template.uriTemplate }, Iterable.flatMap(parts, Struct.get('names'))),
                    handle: (uri) => forward(template.uriTemplate, { uri }, (source) => source.readResource(uri)),
                });
            },
        }),
        register<McpSchema.Prompt, Target>(route, {
            items: Struct.get('prompts'),
            key: Struct.get('name'),
            current: () => Array.map(server.prompts, ({ prompt, annotations }) => Tuple.make(prompt.name, annotations)),
            add: (forward, prompt, annotations) =>
                server.addPrompt({ prompt, annotations, completions: completions(forward, { type: 'ref/prompt', name: prompt.name }, Iterable.map(prompt.arguments ?? [], Struct.get('name'))), handle: (args) => forward(prompt.name, args, (source) => source.getPrompt(prompt.name, args)) }),
        }),
    ]);
    const [reported, eventQueue, following, activeSources] = yield* Effect.all([Ref.make<readonly string[]>([]), Queue.unbounded<{ readonly label: string; readonly event: Result.Result<typeof Event.Type, Error> }>(), FiberMap.make<string>(), Ref.make<Record.ReadonlyRecord<string, Upstream<Target>>>({})]);
    yield* Stream.zipLatestAll(...Array.map(sources, Stream.prepend([Array.empty<Upstream<Target>>()]))).pipe(
        Stream.map(Array.flatten),
        Stream.runForEach(
            Effect.fnUntraced(
                function* (current: readonly Upstream<Target>[]) {
                    const nextTools: ToolRoutes<Target> = Record.map(yield* partitionUpstream(current, Struct.get('tools'), Struct.get('name'), { localKeys: new Set(Array.map(server.tools, ({ tool }) => tool.name)), reported }), (rows) => ({ tool: Array.headNonEmpty(rows)[1], sources: Array.map(rows, Tuple.get(0)) }));
                    yield* equivalentTools(toolRoutes.pipe(MutableRef.getAndSet(nextTools), Record.map(Struct.get('tool'))), Record.map(nextTools, Struct.get('tool'))) ? Effect.void : server.notifications['notifications/tools/list_changed']({});
                    yield* Effect.forEach(reconcilers, Function.apply(current), { discard: true });
                    yield* notifyListChanged;
                    const now = Record.fromIterableWith(current, (source) => Tuple.make(source.key, source));
                    const before = yield* Ref.getAndSet(activeSources, now);
                    yield* Effect.forEach(
                        Record.keys(before).filter((key) => !Record.has(now, key)),
                        (key) => FiberMap.remove(following, key),
                        { discard: true },
                    );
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
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstreams no longer followed, their last tools stay', cause)),
        Effect.forkScoped,
    );
    yield* deliver(Stream.fromQueue(eventQueue), ({ label, event }) =>
        Option.some({ notice: { event: { upstream: label, ...Result.match(event, { onSuccess: ({ name, target, detail }) => ({ event: name, ...Record.getSomes({ target, detail }) }), onFailure: ({ message }) => ({ events: 'ended', failure: message }) }) } } }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Upstream };
