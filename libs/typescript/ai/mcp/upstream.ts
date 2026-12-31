import { Array, Cause, Context, Data, Duration, Effect, Exit, FiberMap, Function, Iterable, Layer, Match, Number, Option, Predicate, pipe, Queue, RcRef, Record, Ref, Result, Schema, Scope, Stream, Struct, Tuple } from 'effect';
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

type CallArguments = Record.ReadonlyRecord<string, unknown>;
type Forward<P> = <B, E, R>(id: string, args: CallArguments, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) => Effect.Effect<B, E | Refused, R>;
type HttpOptions<E, R> = SourceOptions<R> & ({ readonly endpoint: URL; readonly key?: string | undefined } | { readonly endpoint: Effect.Effect<{ readonly url: URL; readonly headers?: Readonly<Record<string, string>> | undefined }, E, R>; readonly key: string });
type OfferedBy<Sources> = Sources extends readonly (infer Source)[] ? Source : Sources;
type Offers<P, R> = Stream.Stream<readonly Upstream<P>[], never, R>;
type Refused = McpSchema.InternalError | McpSchema.InvalidParams;
type Route<P> = (offers: Array.NonEmptyReadonlyArray<Upstream<P>>, args: CallArguments) => Effect.Effect<Upstream<P>, Refused>;
type StdioOptions<R> = SourceOptions<R> & { readonly command: ChildProcess.Command; readonly key?: string | undefined };
type ToolRoutes<P> = Record.ReadonlyRecord<string, { readonly tool: McpSchema.Tool; readonly sources: Array.NonEmptyReadonlyArray<Upstream<P>> }>;

interface Filter {
    readonly allow?: readonly (string | RegExp)[] | undefined;
    readonly deny?: readonly (string | RegExp)[] | undefined;
}

interface Session {
    readonly key: string;
    readonly identity: unknown;
    readonly serves: <Sub extends Rpc.Any>(group: RpcGroup.RpcGroup<Sub>) => boolean;
    readonly client: {
        readonly [Request in RpcGroup.Rpcs<typeof PeerTools> as Request['_tag']]: (input: undefined extends Rpc.Payload<Request> ? undefined : Rpc.Payload<Request>) => Effect.Effect<Rpc.Success<Request>, { readonly message: string }>;
    };
}

interface SourceOptions<R> {
    readonly label?: string | undefined;
    readonly prefix?: string | undefined;
    readonly filters?: { readonly [Kind in keyof typeof Listing.Type]?: Filter } | undefined;
    readonly annotations?: Context.Context<never> | undefined;
    readonly presence?: Stream.Stream<boolean, never, R> | undefined;
    readonly onCall?: Effect.Effect<void, never, McpSchema.McpRequestContext> | undefined;
    readonly refreshInterval?: Duration.Input | undefined;
}

const Event = Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) });
const Listing = Schema.Struct({ tools: Schema.Array(McpSchema.Tool), resources: Schema.Array(McpSchema.Resource), resourceTemplates: Schema.Array(McpSchema.ResourceTemplate), prompts: Schema.Array(McpSchema.Prompt) });

class Upstream<P = unknown> extends Data.Class<
    typeof Listing.Type & {
        readonly peer: P;
        readonly key: string;
        readonly label: string;
        readonly annotations: Context.Context<never>;
        readonly events: Stream.Stream<typeof Event.Type, Error>;
        readonly callTool: (name: string, args: CallArguments) => Effect.Effect<McpSchema.CallToolResult, Refused, McpSchema.McpRequestContext>;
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
            Effect.map(Effect.isEffect(endpoint) ? endpoint : Effect.succeed({ url: endpoint }), (location) => (protocol: McpClient.Transport['protocol']) => McpClient.http({ ...location, protocol })),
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
                const [currentEntries, incoming] = Array.partition(sessions, (session) => Result.fromNullishOr(cache.get(session), () => session).pipe(Result.map((source) => Tuple.make(session, source))));
                const [newEntries, failures] = yield* Effect.partition(incoming, (session) => Effect.map(offerOf(session, label(session), events(session)), (source) => Tuple.make(session, source)), { concurrency: 'unbounded' });
                yield* Effect.forEach(failures, (cause) => Effect.logError('peer left out, its tools could not be listed', cause), { discard: true });
                const current = new Map([...currentEntries, ...newEntries]);
                return Tuple.make(current, [current.values().toArray()]);
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

const allows = (key: string, { allow, deny = [] }: Filter = {}) => {
    const hits = (pattern: string | RegExp) => (Predicate.isString(pattern) ? pattern === key : key.search(pattern) >= 0);
    return (allow?.some(hits) ?? true) && !deny.some(hits);
};

const exposeNamed = <A extends { readonly name: string }>(prefix: string, items: readonly A[], filter: Filter | undefined) =>
    Record.fromIterableBy(
        items.filter(({ name }) => allows(name, filter)),
        ({ name }) => `${prefix}${name}`,
    );

// --- [SESSIONS]

const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isMcpError = Schema.is(McpSchema.McpError);

const isSessionExpired = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.tag('ClosedError', ({ sessionExpired }) => sessionExpired === true),
    Match.tag('HttpError', ({ status }) => status === HttpStatus.fromLiteral('Unauthorized') || status === HttpStatus.fromLiteral('Forbidden')),
    Match.orElse(Function.constFalse),
);

const isDisconnected = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.tag('ClosedError', 'TransportError', 'TimeoutError', Function.constTrue),
    Match.tag('HttpError', (reason) => isSessionExpired(reason) || reason.status === HttpStatus.fromLiteral('NotFound') || reason.status >= HttpStatus.fromLiteral('InternalServerError')),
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

const openSession = Effect.fnUntraced(function* (implementation: McpSchema.Implementation) {
    const [client, transport, count] = yield* Effect.all([McpClient.make(implementation), McpClient.Transport, Ref.make(0)]);
    const { protocol } = transport;
    const metadata = Predicate.isTagged(protocol.runtime, 'Stateless') ? { _meta: { 'io.modelcontextprotocol/protocolVersion': protocol.protocolVersion, 'io.modelcontextprotocol/clientInfo': implementation, 'io.modelcontextprotocol/clientCapabilities': {} } } : {};
    const request = <S extends Schema.Top>({ _tag, successSchema }: { readonly _tag: string; readonly successSchema: S }) => {
        const invalid = (cause: unknown) => McpClientError.McpClientError.make({ reason: McpClientError.ValidationError.make({ description: `Invalid MCP ${_tag} payload or result`, cause }) });
        const codecs = Option.filter(Option.fromUndefinedOr(protocol.clientRpcs.requests.get(_tag)), Rpc.isRpc).pipe(Option.map((rpc) => protocol.payloadCodecs(rpc)));
        const decodeResult = Schema.decodeUnknownEffect(successSchema);
        return Effect.fnUntraced(function* (params: object) {
            const { decode, encode } = yield* Effect.fromOption(codecs, () => McpClientError.McpClientError.make({ reason: McpClientError.UnsupportedError.make({ description: `MCP ${protocol.protocolVersion} declares no ${_tag}` }) }));
            const payload = yield* decode({ ...params, ...metadata }).pipe(Effect.flatMap(encode), Effect.filterOrFail(Predicate.isReadonlyObject), Effect.mapError(invalid));
            const response = yield* transport.request({ jsonrpc: '2.0', id: `upstream-${yield* Ref.updateAndGet(count, Number.increment)}`, method: _tag, params: payload });
            return yield* 'error' in response ? McpClientError.McpClientError.make({ reason: McpClientError.ProtocolError.make({ code: response.error.code, data: response.error.data, description: response.error.message }) }) : Effect.mapError(decodeResult(response.result), invalid);
        });
    };
    const templates = request(McpSchema.ListResourceTemplates);
    return {
        client,
        complete: client.capabilities.completions === undefined ? Function.constant(Effect.succeed(McpSchema.CompleteResult.empty)) : request(McpSchema.Complete),
        list: Effect.all({
            tools: client.listTools(),
            resources: client.listResources(),
            resourceTemplates:
                client.capabilities.resources === undefined
                    ? Effect.succeed([])
                    : Stream.runCollect(Stream.paginate({}, (params: { readonly cursor?: string }) => Effect.map(templates(params), ({ resourceTemplates, nextCursor }) => Tuple.make(resourceTemplates, Option.bindTo(Option.fromUndefinedOr(nextCursor), 'cursor'))))),
            prompts: client.listPrompts(),
        }),
    };
});

// --- [SOURCES]

const equivalentResultListings = Result.makeEquivalence(Schema.toEquivalence(Listing), Function.constTrue);
const isRpcError = Schema.is(RpcClientError.RpcClientError);

const displayCommand = (command: ChildProcess.Command): string => (ChildProcess.isStandardCommand(command) ? CommandLine.display([command.command, ...command.args]) : [command.left, command.right].map(displayCommand).join(' | '));

const connect = <Target, E extends Error, R, RT>(
    { peer, key, label, filters = {}, prefix = '', annotations = Context.empty(), onCall, presence = Stream.succeed(true), refreshInterval = '30 seconds' }: SourceOptions<R> & { readonly peer: Target; readonly key: string; readonly label: string },
    transports: Effect.Effect<(protocol: McpClient.Transport['protocol']) => Effect.Effect<McpClient.Transport, McpClientError.McpClientError, RT>, E, R>,
): Offers<Target, R | Exclude<RT, Scope.Scope> | Server> => {
    const open = Effect.gen(function* () {
        const [transportOf, { implementation }, scope] = yield* Effect.all([transports, Server, Effect.scope]);
        const negotiate = Effect.fnUntraced(function* (protocol: McpClient.Transport['protocol']) {
            const attempt = yield* Scope.fork(scope);
            return yield* openSession(implementation).pipe(
                Effect.provideServiceEffect(McpClient.Transport, transportOf(protocol)),
                Scope.provide(attempt),
                Effect.onError((cause) => Scope.close(attempt, Exit.failCause(cause))),
            );
        });
        return yield* Effect.firstSuccessOf(Array.map(PROTOCOLS, negotiate));
    });
    const live = Effect.gen(function* () {
        const acquire = Effect.bind(open, 'invalidate', (): Effect.Effect<Effect.Effect<void>> => Effect.cached(RcRef.invalidate(connection)));
        const [connection, stale, services, scope] = yield* Effect.all([RcRef.make({ acquire, idleTimeToLive: Duration.infinity }), Queue.dropping<void>(1), Effect.context<never>(), Effect.scope]);
        const run = <A>(use: (session: Effect.Success<typeof open>) => Effect.Effect<A, McpClientError.McpClientError>) =>
            RcRef.get(connection).pipe(
                Effect.flatMap((session) => Effect.tapError(use(session), ({ reason }) => (isDisconnected(reason) ? Effect.uninterruptible(session.invalidate) : Effect.void))),
                Effect.scoped,
                Effect.retry({ times: 1, while: (error) => McpClientError.isMcpClientError(error) && isSessionExpired(error.reason) }),
                Effect.updateContext((current: Context.Context<never>) => Context.merge(services, current)),
            );
        const answer = <A>(use: (session: Effect.Success<typeof open>) => Effect.Effect<A, McpClientError.McpClientError>) => Effect.mapError(run(use), toProtocolError(`${label}: no answer, open it and call again`));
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
                callTool: Effect.fnUntraced(function* (name: string, args: CallArguments) {
                    const tool = yield* lookup(tools, name);
                    yield* onCall ?? Effect.void;
                    return yield* answer(({ client }) => client.callTool({ tool, arguments: args })).pipe(Effect.tapErrorTag('InvalidParams', () => Queue.offer(stale, undefined)));
                }),
                readResource: (uri) => answer(({ client }) => client.readResource({ uri })),
                getPrompt: (name, args) => Effect.flatMap(lookup(prompts, name), (prompt) => answer(({ client }) => client.getPrompt({ prompt, arguments: args }))),
                complete: Effect.fnUntraced(function* ({ ref, ...payload }: Parameters<Upstream['complete']>[0]) {
                    const original = 'name' in ref ? { ...ref, name: (yield* lookup(prompts, ref.name)).name } : ref;
                    return yield* answer(({ complete }) => complete({ ...payload, ref: original }));
                }),
            });
        };
        return Stream.merge(Stream.fromQueue(stale), Stream.tick(refreshInterval)).pipe(
            Stream.mapEffect(() => run(({ list }) => list).pipe(Effect.sandbox, Effect.result)),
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

// --- [ROUTING]

const equivalentTools = Schema.toEquivalence(Schema.Record(Schema.String, McpSchema.Tool));
const orInternalError = Effect.mapError(({ message }: Error) => McpSchema.InternalError.make({ message }));

const select = <P>(route: Route<P>, offers: Array.NonEmptyReadonlyArray<Upstream<P>>, args: CallArguments) => (offers.length > 1 ? route(offers, args) : Effect.succeed(Array.headNonEmpty(offers)));

const completions = <P>(forward: Forward<P>, ref: (typeof McpSchema.Complete.payloadSchema.Type)['ref'], names: Iterable<string>) => {
    const id = 'uri' in ref ? ref.uri : ref.name;
    const args = Struct.omit(ref, ['type']);
    return Record.fromIterableWith(names, (name) => Tuple.make(name, (value: string, context: (typeof McpSchema.Complete.payloadSchema.Type)['context']) => orInternalError(forward(id, args, (source) => source.complete({ ref, argument: { name, value }, context })))));
};

const partitionUpstream = <A, P>(sources: readonly Upstream<P>[], items: (source: Upstream<P>) => readonly A[], key: (item: A) => string, { localKeys, reported }: { readonly localKeys: ReadonlySet<string>; readonly reported: Ref.Ref<readonly string[]> }) => {
    const [byKey, conflicts] = pipe(
        Array.flatMap(sources, (source) => Array.cartesian([source], items(source))),
        Array.groupBy(([, item]) => key(item)),
        Record.partition((rows, id) => (localKeys.has(id) ? Result.fail(rows) : Result.succeed(rows))),
    );
    const ids = Record.keys(conflicts);
    return Ref.getAndSet(reported, ids).pipe(
        Effect.map((before) => Array.difference(ids, before)),
        Effect.flatMap(Array.match({ onEmpty: () => Effect.void, onNonEmpty: (fresh) => Effect.annotateLogs(Effect.logError('unregistered, held by this server'), { conflicts: fresh }) })),
        Effect.as(byKey),
    );
};

const register = Effect.fnUntraced(function* <A, P>(
    route: Route<P>,
    { items, key, current, add }: { readonly items: (source: Upstream<P>) => readonly A[]; readonly key: (item: A) => string; readonly current: () => readonly (readonly [string, Context.Context<never>])[]; readonly add: (forward: Forward<P>, item: A, annotations: Context.Context<never>) => Effect.Effect<void> },
) {
    const reported = yield* Ref.make<readonly string[]>([]);
    const state = yield* Ref.make({ entries: Record.empty<string, { readonly item: A; readonly annotations: Context.Context<never> }>(), routes: Record.empty<string, Array.NonEmptyReadonlyArray<Upstream<P>>>() });
    const routes = state.pipe(Ref.get, Effect.map(Struct.get('routes')));
    const forward: Forward<P> = Effect.fnUntraced(function* (id, args, use) {
        const rows = yield* Effect.fromOption(Record.get(yield* routes, id), () => McpSchema.InternalError.make({ message: `${id}: no upstream serving, call again after its application launches` }));
        return yield* use(yield* select(route, rows, args));
    });
    return Effect.fnUntraced(function* (sources: readonly Upstream<P>[]) {
        const { entries } = yield* Ref.get(state);
        const localKeys = new Set(Array.filterMap(current(), ([id, annotations]) => (entries[id]?.annotations === annotations ? Result.failVoid : Result.succeed(id))));
        const byKey = yield* partitionUpstream(sources, items, key, { localKeys, reported });
        const fresh = Record.filterMap(byKey, ([[source, item]], id) =>
            Record.get(entries, id).pipe(Option.map(Struct.get('item')), Option.contains(item)) ? Result.failVoid : Result.succeed({ item, annotations: Context.merge(source.annotations, Context.make(Annotations.Visibility, routes.pipe(Effect.map(Record.has(id))))) }),
        );
        yield* Ref.set(state, { routes: Record.map(byKey, Array.map(Tuple.get(0))), entries: { ...entries, ...fresh } });
        yield* Effect.forEach(Record.values(fresh), ({ item, annotations }) => add(forward, item, annotations), { discard: true });
    });
});

const serveUpstreams = Effect.fnUntraced(function* <Target, R>(sources: readonly Stream.Stream<readonly Upstream<Target>[], never, R>[], route: Route<Target>) {
    const [server, { notifyListChanged, deliver }] = yield* Effect.all([McpServer.McpServer, Server]);
    const toolRoutes = yield* Ref.make<ToolRoutes<Target>>({});
    const visible = ({ annotations }: Upstream<Target>) => Context.get(annotations, Annotations.Visibility);
    yield* server.addToolSource({
        owns: (name) => Record.has(Ref.getUnsafe(toolRoutes), name),
        list: Ref.get(toolRoutes).pipe(
            Effect.flatMap((routes) => Effect.filter(Record.values(routes), (entry) => Effect.map(Effect.findFirst(entry.sources, visible), Option.isSome))),
            Effect.map(Array.map(Struct.get('tool'))),
            orInternalError,
        ),
        call: Effect.fnUntraced(function* (name, args) {
            const offers = yield* Effect.fromOption(Record.get(yield* Ref.get(toolRoutes), name));
            const available = yield* orInternalError(Effect.filter(offers.sources, visible)).pipe(Effect.filterOrFail(Array.isArrayNonEmpty));
            return yield* (yield* select(route, available, args)).callTool(name, args);
        }),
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
    const [reported, eventQueue, following, activeSources] = yield* Effect.all([Ref.make<readonly string[]>([]), Queue.unbounded<Schema.JsonObject>(), FiberMap.make<string>(), Ref.make<Record.ReadonlyRecord<string, Upstream<Target>>>({})]);
    const follow = ({ events, label, key }: Upstream<Target>) =>
        events.pipe(
            Stream.map(({ name, target, detail }) => ({ event: name, ...Record.getSomes({ target, detail }) })),
            Stream.tapError((error) => Effect.logWarning(`${key}: events ended`, error)),
            Stream.catch(({ message }) => Stream.succeed({ events: 'ended', failure: message })),
            Stream.runForEach((event) => Queue.offer(eventQueue, { upstream: label, ...event })),
            FiberMap.run(following, key),
        );
    yield* Stream.zipLatestAll(...Array.map(sources, Stream.prepend([Array.empty<Upstream<Target>>()]))).pipe(
        Stream.map(Array.flatten),
        Stream.runForEach(
            Effect.fnUntraced(
                function* (current: readonly Upstream<Target>[]) {
                    const nextTools: ToolRoutes<Target> = Record.map(yield* partitionUpstream(current, Struct.get('tools'), Struct.get('name'), { localKeys: new Set(Array.map(server.tools, ({ tool }) => tool.name)), reported }), (rows) => ({ tool: Array.headNonEmpty(rows)[1], sources: Array.map(rows, Tuple.get(0)) }));
                    const previous = yield* Ref.getAndSet(toolRoutes, nextTools);
                    yield* equivalentTools(Record.map(previous, Struct.get('tool')), Record.map(nextTools, Struct.get('tool'))) ? Effect.void : server.notifications['notifications/tools/list_changed']({});
                    yield* Effect.forEach(reconcilers, Function.apply(current), { discard: true });
                    yield* notifyListChanged;
                    const now = Record.fromIterableBy(current, Struct.get('key'));
                    const before = yield* Ref.getAndSet(activeSources, now);
                    yield* Effect.forEach(
                        Record.keys(before).filter((key) => !Record.has(now, key)),
                        (key) => FiberMap.remove(following, key),
                        { discard: true },
                    );
                    yield* Effect.forEach(
                        Record.values(now).filter((source) => before[source.key] !== source),
                        follow,
                        { discard: true },
                    );
                },
                Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstream registration failed', cause)),
            ),
        ),
        Effect.tapCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstreams no longer followed, their last tools stay', cause)),
        Effect.forkScoped,
    );
    yield* deliver(Stream.fromQueue(eventQueue), (event) => Option.some({ notice: { event } }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Upstream };
