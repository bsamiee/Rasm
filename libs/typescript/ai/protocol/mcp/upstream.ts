import { Report, Row } from '@rasm/agent-report';
import manifest from '@rasm/mcp/package.json' with { type: 'json' };
import type { Peer } from '@rasm/rpc/peer';
import { Array, Cause, Context, Data, Duration, Effect, Equal, FiberMap, Function, Match, Option, Predicate, pipe, Queue, RcRef, Record, Ref, Result, Schedule, Schema, Stream, Struct, Tuple } from 'effect';
import { McpClient, McpClientError, McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { SecureRandom } from 'effect/crypto';
import type { HttpClient } from 'effect/http';
import { Rpc, RpcClientError, type RpcGroup } from 'effect/rpc';
import { LinkedTools } from '#/linked-tools';
import { Handles } from '#/server';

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
type ToolCallInput = Rpc.Payload<Extract<RpcGroup.Rpcs<typeof LinkedTools.Rpcs>, { readonly _tag: 'tools/call' }>>;
type ToolPeer<Identity> = Pick<Peer<RpcGroup.Rpcs<typeof LinkedTools.Rpcs>, Identity>, 'key' | 'identity' | 'serves'> & {
    readonly client: {
        readonly 'tools/list': (input: undefined) => Effect.Effect<McpSchema.ListToolsResult, { readonly message: string }>;
        readonly 'tools/call': (input: ToolCallInput) => Effect.Effect<McpSchema.CallToolResult, { readonly message: string }>;
    };
};
type Route<P> = (peers: Array.NonEmptyReadonlyArray<P>, given: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<P, McpSchema.InvalidParams>;
interface Primitive<A, P> {
    readonly items: (source: Upstream<P>) => readonly A[];
    readonly key: (item: A) => string;
    readonly registered: () => readonly (readonly [string, Context.Context<never>])[];
    readonly add: (forward: <B, E, R>(at: string, given: Record.ReadonlyRecord<string, unknown>, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) => Effect.Effect<B, E | McpSchema.InternalError | McpSchema.InvalidParams, R>, item: A, annotations: Context.Context<never>) => Effect.Effect<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIENT_INFO = Struct.pick(manifest, ['name', 'version', 'description']);
const PROTOCOLS = Array.filter(Handles.protocols, (adapter) => adapter.protocolVersion !== McpProtocol.v2024_11_05.protocolVersion);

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
    static readonly serve = Effect.fnUntraced(function* <const Targets extends Array.NonEmptyReadonlyArray<unknown>, R>(
        sources: { readonly [K in keyof Targets]: Stream.Stream<readonly Upstream<Targets[K]>[], never, R> } & Array.NonEmptyReadonlyArray<Stream.Stream<readonly Upstream<unknown>[], never, R>>,
        { route }: { readonly route: Route<Targets[number]> },
    ) {
        type Target = Targets[number];
        const streams: Array.NonEmptyReadonlyArray<Stream.Stream<readonly Upstream<Target>[], never, R>> = sources;
        const [server, { notifyListChanged, events }] = yield* Effect.all([McpServer.McpServer, Handles]);
        const reconcilers = yield* Effect.all([
            register<McpSchema.Tool, Target>(route, {
                items: Struct.get('tools'),
                key: Struct.get('name'),
                registered: () => Array.map(server.tools, ({ tool, annotations }) => [tool.name, annotations] as const),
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
                registered: () => Array.map(server.resources, ({ resource, annotations }) => [resource.uri, annotations] as const),
                add: (forward, resource, annotations) => server.addResource({ resource, annotations, handle: Handles.orInternalError(forward(resource.uri, { uri: resource.uri }, (source) => source.read(resource.uri))) }),
            }),
            register<McpSchema.ResourceTemplate, Target>(route, {
                items: Struct.get('templates'),
                key: Struct.get('uriTemplate'),
                registered: () => Array.map(server.resourceTemplates, ({ template, annotations }) => [template.uriTemplate, annotations] as const),
                add: (forward, template, annotations) => {
                    const { routerPath, names } = compileUriTemplate(template.uriTemplate);
                    return server.addResourceTemplate({
                        template,
                        annotations,
                        routerPath,
                        completions: Record.fromIterableWith(names, (name) => [name, (value, context) => Handles.orInternalError(forward(template.uriTemplate, { uri: template.uriTemplate }, (source) => source.complete({ ref: { type: 'ref/resource', uri: template.uriTemplate }, argument: { name, value }, context })))]),
                        handle: (uri) => forward(template.uriTemplate, { uri }, (source) => source.read(uri)),
                    });
                },
            }),
            register<McpSchema.Prompt, Target>(route, {
                items: Struct.get('prompts'),
                key: Struct.get('name'),
                registered: () => Array.map(server.prompts, ({ prompt, annotations }) => [prompt.name, annotations] as const),
                add: (forward, prompt, annotations) =>
                    server.addPrompt({
                        prompt,
                        annotations,
                        completions: Record.fromIterableWith(prompt.arguments ?? [], ({ name }) => [name, (value, context) => Handles.orInternalError(forward(prompt.name, { name: prompt.name }, (source) => source.complete({ ref: { type: 'ref/prompt', name: prompt.name }, argument: { name, value }, context })))]),
                        handle: (given) => forward(prompt.name, given, (source) => source.get(prompt.name, given)),
                    }),
            }),
        ]);
        const [eventQueue, following, followed] = yield* Effect.all([Queue.unbounded<{ readonly label: string; readonly event: Result.Result<UpstreamEvent, Error> }>(), FiberMap.make<string>(), Ref.make<Record.ReadonlyRecord<string, Upstream<Target>>>({})]);
        const follow = ({ key, label, events: stream }: Upstream<Target>) =>
            stream.pipe(
                Stream.tapError((error) => Effect.logWarning(`${key}: events ended`, error)),
                Stream.result,
                Stream.runForEach((event) => Queue.offer(eventQueue, { label, event })),
            );
        const reconcile = Effect.fnUntraced(
            function* (current: readonly Upstream<Target>[]) {
                yield* Effect.forEach(reconcilers, (apply) => apply(current), { discard: true });
                yield* notifyListChanged;
                const now = Record.fromIterableWith(current, (source) => [source.key, source] as const);
                const before = yield* Ref.getAndSet(followed, now);
                yield* Effect.forEach(Record.keys(before), (key) => (Record.has(now, key) ? Effect.void : FiberMap.remove(following, key)), { discard: true });
                yield* Effect.forEach(Record.toEntries(now), ([key, source]) => (before[key] === source ? Effect.void : FiberMap.run(following, key, follow(source))), { discard: true });
            },
            Effect.catchCauseIf(Predicate.not(Cause.hasInterruptsOnly), (cause) => Effect.logError('upstream registration failed', cause)),
        );
        yield* Stream.zipLatestAll(...Array.map(streams, Stream.prepend([Array.empty<Upstream<Target>>()]))).pipe(Stream.map(Array.flatten), Stream.runForEach(reconcile), Effect.forkScoped);
        yield* events({
            stream: Stream.fromQueue(eventQueue),
            route: ({ label, event }) =>
                Option.some({
                    notice: {
                        push: false,
                        text: Result.match(event, {
                            onSuccess: ({ name, target, detail }) => Report.text(new Report({ rows: [new Row({ head: [label, name, ...Option.toArray(target)], rows: Option.match(detail, { onNone: Array.empty, onSome: (held) => Report.of(held).rows }) })] })),
                            onFailure: ({ message }) => `${label}: events ended, ${message}`,
                        }),
                    },
                }),
        });
    });
    static readonly fromPeers = <Session extends ToolPeer<unknown>>(
        changes: Stream.Stream<readonly Session[]>,
        options: {
            readonly label: (peer: Session) => string;
            readonly events?: (peer: Session) => Stream.Stream<UpstreamEvent, RpcClientError.RpcClientError | Error>;
        },
    ) => {
        const connect = Effect.fnUntraced(function* (peer: Session) {
            const peerLabel = options.label(peer);
            const { tools } = yield* peer.serves(LinkedTools.Rpcs) ? peer.client['tools/list'](undefined) : Effect.succeed(McpSchema.ListToolsResult.make({ tools: [] }));
            const unserved = () => McpSchema.InternalError.make({ message: `${peerLabel}: serves tools alone` });
            const events = options.events === undefined ? Stream.empty : options.events(peer).pipe(Stream.catchIf(Schema.is(RpcClientError.RpcClientError), (error) => Stream.fromEffectDrain(Effect.logInfo(`${peer.key}: events ended`, error))));
            const source = new Upstream<Session['identity']>({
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
                    Effect.flatMap(McpSchema.McpRequestContext, (request) => peer.client['tools/call']({ name, arguments: given, context: Struct.pick(request, ['clientId', 'protocolVersion', 'clientCapabilities']), _meta: request.requestMetadata })).pipe(
                        Effect.mapError(refuse(`${peerLabel}: disconnected, call again after it reconnects`)),
                    ),
                read: unserved,
                get: unserved,
                complete: unserved,
            });
            return [peer, source] as const;
        });
        return changes.pipe(
            Stream.mapAccumEffect(
                (): ReadonlyMap<Session, Upstream<Session['identity']>> => new Map(),
                (held, peers) => {
                    const kept = Array.filterMap(peers, (peer) => Result.map(Result.fromNullishOr(held.get(peer), Function.constVoid), (source) => [peer, source] as const));
                    return pipe(
                        Array.filter(peers, (peer) => !held.has(peer)),
                        Effect.partition(connect, { concurrency: 'unbounded' }),
                        Effect.tap(([, refused]) => Effect.forEach(refused, (cause) => Effect.logError('linked peer: tool listing failed', cause), { discard: true })),
                        Effect.map(([joined]) => {
                            const current: ReadonlyMap<Session, Upstream<Session['identity']>> = new Map([...kept, ...joined]);
                            return [current, [current.values().toArray()]] as const;
                        }),
                    );
                },
            ),
        );
    };
    static readonly fromHttp = <Target, E extends Error, R>({
        peer,
        key,
        label,
        filters = {},
        prefix = '',
        endpoint,
        presence = Stream.succeed(true),
        annotations = Context.empty(),
        refresh,
    }: {
        readonly peer: Target;
        readonly key: string;
        readonly label: string;
        readonly filters?: { readonly tools?: Filter; readonly resources?: Filter; readonly templates?: Filter; readonly prompts?: Filter };
        readonly prefix?: string;
        readonly endpoint: Effect.Effect<{ readonly url: URL; readonly headers: Readonly<Record<string, string>> }, E, R>;
        readonly presence?: Stream.Stream<boolean, never, R>;
        readonly annotations?: Context.Context<never>;
        readonly refresh: Duration.Input;
    }): Stream.Stream<readonly Upstream<Target>[], never, R | HttpClient.HttpClient | SecureRandom.SecureRandom> => {
        const expose = <A extends { readonly name: string }>(items: readonly A[], filter: Filter | undefined) => Record.fromEntries(Array.filterMap(items, (item) => (allows(item.name, filter) ? Result.succeed([`${prefix}${item.name}`, item] as const) : Result.failVoid)));
        const refused = refuse(`${label}: no answer, open it and call again`);
        const connect = Effect.flatMap(endpoint, (at) =>
            Effect.mapError(
                Effect.flip(Effect.forEach(PROTOCOLS, (protocol) => Effect.flip(Effect.all({ client: McpClient.make(CLIENT_INFO), transport: McpClient.Transport }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.http({ ...at, protocol })))))),
                (failures) => new Cause.UnknownError(failures, `${key}: no MCP protocol answered, ${Array.map(failures, Struct.get('message')).join('; ')}`),
            ),
        );
        const connected = Effect.gen(function* () {
            const [connection, stale, services] = yield* Effect.all([RcRef.make({ acquire: connect, idleTimeToLive: Duration.infinity }), Queue.dropping<void>(1), Effect.context<SecureRandom.SecureRandom>()]);
            const run = <A>(use: (opened: Parameters<typeof list>[0]) => Effect.Effect<A, McpClientError.McpClientError, SecureRandom.SecureRandom>) =>
                RcRef.get(connection).pipe(
                    Effect.flatMap((opened) => Effect.tapError(use(opened), ({ reason }) => (reason.pipe(disconnects, Option.isSome) ? RcRef.invalidate(connection) : Effect.void))),
                    Effect.scoped,
                    Effect.retry({ times: 1, while: (error) => McpClientError.isMcpClientError(error) && Option.contains(disconnects(error.reason), 'expired') }),
                    Effect.updateContext((request: Context.Context<never>) => Context.merge(services, request)),
                );
            const toUpstream = (listing: Listing) => {
                const [tools, prompts] = [expose(listing.tools, filters.tools), expose(listing.prompts, filters.prompts)];
                const found = <A>(rows: Record.ReadonlyRecord<string, A>, name: string) => Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: `${name}: not listed by ${label}` }));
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
                    call: (name, given) =>
                        Effect.flatMap(found(tools, name), (tool) =>
                            run(({ client }) => client.callTool({ tool, arguments: given })).pipe(
                                Effect.mapError(refused),
                                Effect.tapErrorTag('InvalidParams', () => Queue.offer(stale, undefined)),
                            ),
                        ),
                    read: (uri) => run(({ client }) => client.readResource({ uri })).pipe(Effect.mapError(refused)),
                    get: (name, given) => Effect.flatMap(found(prompts, name), (prompt) => run(({ client }) => client.getPrompt({ prompt, arguments: given })).pipe(Effect.mapError(refused))),
                    complete: (payload) => run(({ client, transport }) => (client.capabilities.completions === undefined ? Effect.succeed(McpSchema.CompleteResult.empty) : request(transport, McpSchema.Complete, payload))).pipe(Effect.mapError(refused)),
                });
            };
            return Stream.merge(Stream.fromQueue(stale), Stream.fromSchedule(Schedule.spaced(refresh))).pipe(
                Stream.prepend([undefined]),
                Stream.mapEffect(() => run(list).pipe(Effect.sandbox, Effect.result)),
                Stream.changesWith(Result.makeEquivalence(Schema.toEquivalence(Listing), Function.constTrue)),
                Stream.flatMap(
                    Result.match({
                        onFailure: (cause) => Stream.fromEffectDrain(Effect.logWarning(`${key}: no answer, last listing stays`, cause)),
                        onSuccess: (listing) => Stream.fromEffect(Effect.as(Effect.logInfo(`${key}: answering`), [toUpstream(listing)])),
                    }),
                ),
            );
        });
        return presence.pipe(
            Stream.changes,
            Stream.switchMap((present) => Stream.prepend(present ? Stream.unwrap(connected) : Stream.empty, [Array.empty<Upstream<Target>>()])),
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const list = ({ client, transport }: { readonly client: McpClient.McpClient; readonly transport: McpClient.Transport }) =>
    Effect.all({
        tools: client.listTools(),
        resources: client.listResources(),
        templates:
            client.capabilities.resources === undefined
                ? Effect.succeed([])
                : Stream.runCollect(Stream.paginate({}, (params: { readonly cursor?: string }) => Effect.map(request(transport, McpSchema.ListResourceTemplates, params), ({ resourceTemplates, nextCursor }) => [resourceTemplates, Option.map(Option.fromUndefinedOr(nextCursor), (cursor) => ({ cursor }))] as const))),
        prompts: client.listPrompts(),
    });
const allows = (key: string, { allow, deny = [] }: Filter = {}) => {
    const hits = (pattern: string | RegExp) => (Predicate.isString(pattern) ? pattern === key : pattern.test(key));
    return (allow?.some(hits) ?? true) && !deny.some(hits);
};
const disconnects = Match.type<McpClientError.McpClientErrorReason>().pipe(
    Match.tag('ClosedError', ({ sessionExpired }) => (sessionExpired === true ? ('expired' as const) : ('unreachable' as const))),
    Match.tag('TransportError', 'TimeoutError', () => 'unreachable' as const),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === 401 || status === 403 }, () => 'expired' as const),
    Match.when({ _tag: 'HttpError', status: (status: number) => status === 404 || status >= 500 }, () => 'unreachable' as const),
    Match.option,
);
const refuse =
    (unanswered: string) =>
    (error: { readonly message: string }): McpSchema.InvalidParams | McpSchema.InternalError =>
        Match.value(error).pipe(
            Match.when(Schema.is(McpSchema.InvalidParams), (invalid) => invalid),
            Match.when(Schema.is(McpSchema.McpError), ({ message }) => McpSchema.InternalError.make({ message })),
            Match.when(McpClientError.isMcpClientError, ({ reason }) =>
                Match.value(reason).pipe(
                    Match.when({ code: McpSchema.INVALID_PARAMS_ERROR_CODE }, ({ description, message }) => McpSchema.InvalidParams.make({ message: description ?? message })),
                    Match.when(
                        (each) => each.pipe(disconnects, Option.isSome),
                        () => McpSchema.InternalError.make({ message: unanswered }),
                    ),
                    Match.orElse(({ message }) => McpSchema.InternalError.make({ message })),
                ),
            ),
            Match.orElse(() => McpSchema.InternalError.make({ message: unanswered })),
        );
const compileUriTemplate = (template: string) => {
    const [, parts] = Array.mapAccum(template.matchAll(/\{(?<operator>[#&+./;?]?)(?<names>[^}]+)\}|[^{]+/gu).toArray(), 0, (count, [text, operator = '', names]) =>
        names === undefined ? [count, { path: text.replaceAll(':', '::'), names: [] }] : [count + 1, { path: Option.getOrElse(Record.get<string, string>({ '+': '*', '#': '*', '?': '', '&': '' }, operator), () => `:${count}`), names: Array.map(names.split(','), (name) => name.replace(/\*$|:\d+$/u, '')) }],
    );
    return { routerPath: Array.map(parts, Struct.get('path')).join(''), names: Array.flatMap(parts, Struct.get('names')) };
};
const request = Effect.fnUntraced(function* <S extends Schema.Top>(transport: McpClient.Transport, rpc: { readonly _tag: string; readonly successSchema: S }, params: object) {
    const invalid = (cause: unknown) => McpClientError.McpClientError.make({ reason: McpClientError.ValidationError.make({ description: `Invalid MCP ${rpc._tag} payload or result`, cause }) });
    const declared = yield* Effect.fromOption(Option.filter(Option.fromUndefinedOr(transport.protocol.clientRpcs.requests.get(rpc._tag)), Rpc.isRpc), () =>
        McpClientError.McpClientError.make({ reason: McpClientError.UnsupportedError.make({ description: `MCP ${transport.protocol.protocolVersion} declares no ${rpc._tag}` }) }),
    );
    const [codecs, meta] = [transport.protocol.payloadCodecs(declared), { 'io.modelcontextprotocol/protocolVersion': transport.protocol.protocolVersion, 'io.modelcontextprotocol/clientInfo': CLIENT_INFO, 'io.modelcontextprotocol/clientCapabilities': {} }];
    const payload = yield* codecs.decode(Predicate.isTagged(transport.protocol.runtime, 'Stateless') ? { ...params, _meta: meta } : params).pipe(Effect.flatMap(codecs.encode), Effect.filterOrFail(Predicate.isReadonlyObject), Effect.mapError(invalid));
    const response = yield* transport.request({ jsonrpc: '2.0', id: yield* SecureRandom.SecureRandom.use((random) => random.uuidV7()), method: rpc._tag, params: payload });
    return yield* 'error' in response ? McpClientError.McpClientError.make({ reason: McpClientError.ProtocolError.make({ code: response.error.code, data: response.error.data, description: response.error.message }) }) : Effect.mapError(Schema.decodeUnknownEffect(rpc.successSchema)(response.result), invalid);
});
const register = Effect.fnUntraced(function* <A, P>(route: Route<P>, { items, key, registered, add }: Primitive<A, P>) {
    const [shown, routes] = yield* Effect.all([Ref.make<Record.ReadonlyRecord<string, { readonly item: A; readonly annotations: Context.Context<never> }>>({}), Ref.make<Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Upstream<P>>>>({})]);
    const forward = Effect.fnUntraced(function* <B, E, R>(at: string, given: Record.ReadonlyRecord<string, unknown>, use: (source: Upstream<P>) => Effect.Effect<B, E, R>) {
        const rows = yield* Effect.fromOption(Record.get(yield* Ref.get(routes), at), () => McpSchema.InternalError.make({ message: `${at}: no upstream serving, call again after its application launches` }));
        const peers = Array.map(rows, Struct.get('peer'));
        const chosen = yield* Array.isReadonlyArrayNonEmpty(Array.tailNonEmpty(peers)) ? route(peers, given) : Effect.succeed(Array.headNonEmpty(peers));
        const source = yield* Effect.fromOption(
            Array.findFirst(rows, ({ peer }) => Equal.equals(peer, chosen)),
            () => McpSchema.InvalidParams.make({ message: `${at}: not served by target, served by ${Array.map(rows, Struct.get('label')).join(', ')}` }),
        );
        return yield* use(source);
    });
    return Effect.fnUntraced(function* (sources: readonly Upstream<P>[]) {
        const previous = yield* Ref.get(shown);
        const owned = new Set(Array.filterMap(registered(), ([at, annotations]) => (previous[at]?.annotations === annotations ? Result.failVoid : Result.succeed(at))));
        const [byKey, shadowed] = pipe(
            Array.flatMap(sources, (source) => Array.cartesian([source], items(source))),
            Array.groupBy(([, item]) => key(item)),
            Record.partition((rows, at) => (owned.has(at) ? Result.fail(rows) : Result.succeed(rows))),
        );
        yield* Record.isEmptyRecord(shadowed) ? Effect.void : Effect.logError(`${Record.keys(shadowed).join(', ')}: unregistered, held by this server`);
        const fresh = Record.filterMap(byKey, ([[source, item]], at) =>
            Option.contains(Option.map(Record.get(previous, at), Struct.get('item')), item) ? Result.failVoid : Result.succeed({ item, annotations: Context.merge(source.annotations, Context.make(Handles.Visibility, Effect.map(Ref.get(routes), Record.has(at)))) }),
        );
        yield* Effect.all([Ref.set(routes, Record.map(byKey, Array.map(Tuple.get(0)))), Ref.update(shown, (kept) => ({ ...kept, ...fresh }))]);
        yield* Effect.forEach(Record.values(fresh), ({ item, annotations }) => add(forward, item, annotations), { discard: true });
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Upstream };
