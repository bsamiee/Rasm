import { ATTR_ERROR_TYPE, ATTR_GEN_AI_OPERATION_NAME, ATTR_GEN_AI_PROMPT_NAME, ATTR_GEN_AI_TOOL_NAME, ATTR_MCP_METHOD_NAME, ATTR_MCP_RESOURCE_URI, ERROR_TYPE_VALUE_OTHER, GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL, METRIC_MCP_SERVER_OPERATION_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Column } from '@rasm/database/schema/column';
import { Problem } from '@rasm/http/message/problem';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { Query } from '@rasm/search/query';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Array, Boolean, Cause, Context, Data, Deferred, Duration, Effect, Exit, Fiber, FiberSet, Formatter, Function, Layer, Number, Option, Order, RcMap, Record, Redacted, Ref, Result, Schema, type Scope, Stream, Struct, SubscriptionRef, Tuple, TxRef, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpProtocol, McpSchema, McpServer, type Tool, type Toolkit } from 'effect/ai';
import { type Aead, SecureRandom } from 'effect/crypto';
import { HttpRouter } from 'effect/http';
import { HttpApiBuilder, type HttpApiEndpoint, HttpApiError } from 'effect/http-api';
import { Jwk, Jwt } from 'effect/jose';
import { Host, NetAddress } from 'effect/net';
import { HandlesApi } from '#/protocol/handles-api';
import { ToolCall } from '#/protocol/tool-call';

// --- [TYPES] ---------------------------------------------------------------------------

type CallOutcome = McpSchema.CallToolResult | McpSchema.InputRequired;
type CallExit = Exit.Exit<CallOutcome, McpSchema.InternalError | Cause.NoSuchElementError>;
type RunningCall = HandleRecord['running'][number] & {
    readonly fiber: Fiber.Fiber<CallOutcome, McpSchema.InternalError | Cause.NoSuchElementError>;
    readonly ends: Stream.Stream<Schema.Json>;
};
type HandleState = Pick<HandleRecord, (typeof COPIED_FIELDS)[number]> & {
    readonly state: Context.Context<never>;
    readonly pending: Record.ReadonlyRecord<string, Schema.Json>;
    readonly held: readonly ((slot: HandleState) => HandleState)[];
    readonly blocks: readonly McpSchema.ContentBlock[];
    readonly polls: number;
    readonly inProgress: number;
    readonly running: readonly RunningCall[];
};
interface CallEnd {
    readonly exit: Option.Option<CallExit>;
    readonly detached: Option.Option<RunningCall>;
}
type RowChange = Data.TaggedEnum<{ Shown: { readonly row: typeof HandlesApi.Row.Type }; Cleared: { readonly key: string } }>;
type Routed = Option.Option<{ readonly notice?: Pick<typeof HandlesApi.Notice.Type, 'event' | 'push'> & { readonly key?: string }; readonly row?: RowChange; readonly state?: Context.Context<never> }>;
type ServerState = Effect.Success<ReturnType<typeof openServerState>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

class HandleRecord extends Schema.Opaque<HandleRecord>()(
    Schema.Struct({
        state: Schema.Record(Schema.String, Schema.Json),
        dropped: Schema.Natural,
        notices: Schema.Array(HandlesApi.Notice),
        handed: Schema.Array(HandlesApi.Notice),
        rows: HandlesApi.Rows,
        calls: Schema.Natural,
        running: Schema.Array(Schema.Struct({ call: Schema.Natural, tool: Schema.String })),
    }),
) {}
const EMPTY_HANDLE: HandleState = { state: Context.empty(), pending: {}, dropped: 0, held: [], notices: [], handed: [], rows: { revision: 0, items: [] }, blocks: [], calls: 0, polls: 0, inProgress: 0, running: [] };
const STORED_FIELDS = [...Struct.keys(HandleRecord.fields), 'pending'] as const;
const COPIED_FIELDS = Struct.keys(Struct.omit(HandleRecord.fields, ['state', 'running']));

// --- [MODELS] --------------------------------------------------------------------------

const ResumedState = Schema.Struct({ handle: Schema.String, issued: Schema.Boolean, state: Schema.OptionFromOptionalKey(Schema.String), aud: Schema.String });
const Leading = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    dropped: Schema.optionalKey(Schema.Natural),
    notices: Schema.optionalKey(HandlesApi.Notice.fields.event.pipe(Schema.Array)),
    early: Schema.optionalKey(Schema.Struct({ ...HandleRecord.fields.running.value.fields, ended: Schema.optionalKey(Schema.Json) })),
    pending: Schema.optionalKey(HandleRecord.fields.running),
});
const LEADING_PROPERTIES = Record.map(Leading.fields, (field) => Schema.toJsonSchemaDocument(field, { onExcessProperty: 'error' }).schema);
const RowChange = Data.taggedEnum<RowChange>();
const isUuidV7 = Schema.is(Column.Uuid);
const isCodedError = Schema.is(Schema.Struct({ code: McpSchema.McpErrorBase.fields.code }));
const isErrorResult = Schema.is(Schema.Struct({ isError: Schema.Literal(true) }));
const isInputRequired = Schema.is(McpSchema.InputRequired);
const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isJsonObject = Schema.is(Schema.Record(Schema.String, Schema.Json));
const isToolJson = Schema.is(McpSchema.ToolJson);
const sameRows = Schema.toEquivalence(HandlesApi.Rows.fields.items);

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentHandle = Context.Reference<Option.Option<TxSubscriptionRef.TxSubscriptionRef<HandleState>>>('@rasm/mcp/server/CurrentHandle', { defaultValue: Option.none });
const activeHandle = CurrentHandle.pipe(Effect.flatMap(Effect.fromOption), Effect.orDie);
const handleState = {
    get: <A>(key: Context.Reference<A>) => activeHandle.pipe(Effect.flatMap(TxSubscriptionRef.get), Effect.map(Struct.get('state')), Effect.map(Context.get(key))),
    update: <A>(key: Context.Reference<A>, change: (current: A) => A) => Effect.flatMap(activeHandle, (slot) => TxSubscriptionRef.update(slot, (before) => ({ ...before, state: Context.add(before.state, key, change(Context.get(before.state, key))) }))),
    set: <A>(key: Context.Reference<A>, value: A) => handleState.update(key, () => value),
    modify: <A, B>(key: Context.Reference<A>, change: (current: A) => readonly [B, A]) =>
        Effect.flatMap(activeHandle, (slot) =>
            TxSubscriptionRef.modify(slot, (before): [B, HandleState] => {
                const [result, next] = change(Context.get(before.state, key));
                return [result, { ...before, state: Context.add(before.state, key, next) }];
            }),
        ),
};

class Handle extends Context.Service<Handle, typeof handleState>()('@rasm/mcp/server/Handle') {
    static readonly current = Effect.map(
        CurrentHandle,
        Option.map(() => handleState),
    );
}

class HandleStore extends Context.Service<
    HandleStore,
    {
        readonly open: (options: { readonly scheme: string; readonly folder: string | undefined }) => Effect.Effect<
            {
                readonly secret: Redacted.Redacted<Jwk.SecretJwk>;
                readonly sequence: number;
                readonly entries: readonly { readonly handle: string; readonly body: HandleRecord }[];
                readonly sync: <Slot>(options: {
                    readonly live: TxSubscriptionRef.TxSubscriptionRef<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<Slot>>>;
                    readonly sequence: TxRef.TxRef<number>;
                    readonly unchanged: (before: Slot | undefined, next: Slot) => boolean;
                    readonly encode: (slot: Slot) => Effect.Effect<HandleRecord>;
                }) => Effect.Effect<void, never, Scope.Scope>;
            },
            Error,
            Scope.Scope
        >;
    }
>()('@rasm/mcp/server/HandleStore') {
    static readonly Record = HandleRecord;
}

class Server extends Context.Service<
    Server,
    {
        readonly uri: (path: string) => string;
        readonly events: <A>(source: { readonly stream: Stream.Stream<A>; readonly route: (event: A, state: Context.Context<never>) => Routed; readonly press?: (key: string) => Effect.Effect<void, Error> }) => Effect.Effect<void, never, Scope.Scope>;
        readonly states: <A>(key: Context.Reference<A>) => Stream.Stream<readonly A[]>;
        readonly persist: <A, RD, RE>(key: string, reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) => Effect.Effect<void, never, RD | RE>;
        readonly drain: Effect.Effect<void>;
        readonly notifyListChanged: Effect.Effect<void, Error>;
        readonly bind: Effect.Effect<typeof HandlesApi.Binding.Type>;
        readonly poll: (handle: string, query: HttpApiEndpoint.Query<typeof HandlesApi.groups.handles.endpoints.poll>['Type']) => Effect.Effect<typeof HandlesApi.PollResult.Type, Cause.NoSuchElementError>;
        readonly press: (handle: string, key: string) => Effect.Effect<void, Cause.NoSuchElementError | McpSchema.InternalError>;
        readonly release: (handle: string) => Effect.Effect<void, Cause.NoSuchElementError>;
    }
>()('@rasm/mcp/server') {
    static readonly Handle = Handle;
    static readonly HandleStore = HandleStore;
    static readonly protocols = Option.getOrThrow(
        Option.liftPredicate(
            Array.sortWith(Record.values(McpProtocol), (adapter: McpProtocol.ProtocolAdapter) => adapter.protocolVersion, Order.flip(Order.String)),
            Array.isArrayNonEmpty,
        ),
    );
    static readonly scheme = Schema.decodeEffect(Schema.String.check(Schema.isPattern(/^[A-Za-z][\d+.A-Za-z-]*$/u)).pipe(Schema.brand('Scheme')));
    static readonly Implementation = Context.Service<McpSchema.Implementation, McpSchema.Implementation>('@rasm/mcp/server/Implementation');
    static readonly Instructions = Context.Reference<readonly string[]>('@rasm/mcp/server/Instructions', { defaultValue: () => [] });
    static readonly Visibility = Context.Reference<Effect.Effect<boolean, Error>>('@rasm/mcp/server/Visibility', { defaultValue: () => Effect.succeed(true) });
    static readonly RowChange = RowChange;
    static readonly orInternalError = Effect.mapError(({ message }: Error) => McpSchema.InternalError.make({ message }));
    static readonly toolkit = <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(toolkit: Toolkit.Toolkit<Tools>, options?: Parameters<typeof ToolCall.register<Tools>>[1]) =>
        Server.pipe(Effect.andThen(ToolCall.register(toolkit, options)), Layer.effectDiscard, Layer.provide(handleMiddleware.layer));
    static readonly layer = Effect.fnUntraced(function* (settings: Parameters<typeof openServerState>[0]) {
        const state = yield* openServerState(settings);
        const service = Server.of({
            uri: (path) => `${state.implementation.name}://${path}`,
            events: ({ stream, route, press }) =>
                Ref.update(state.pressers, Array.appendAll(Array.fromNullishOr(press))).pipe(
                    Effect.andThen(
                        Stream.runForEach(stream, (event) =>
                            Effect.tx(
                                Effect.gen(function* () {
                                    const [at, rows] = yield* Effect.all([state.nextSequence, TxSubscriptionRef.get(state.live)]);
                                    yield* Effect.forEach(
                                        Record.values(rows),
                                        TxSubscriptionRef.update((slot: HandleState): HandleState => {
                                            const step = applyRoute({ limit: state.limit, sequence: at, routed: route(event, slot.state), woken: false });
                                            return slot.inProgress > 0 ? { ...slot, held: [...slot.held, step] } : step(slot);
                                        }),
                                        { discard: true },
                                    );
                                }),
                            ),
                        ),
                    ),
                    Effect.forkScoped,
                    Effect.asVoid,
                ),
            states: (reference) =>
                TxSubscriptionRef.changesStream(state.live).pipe(
                    Stream.switchMap((rows) => Array.match(Record.values(rows), { onEmpty: () => Stream.make(Array.empty<HandleState>()), onNonEmpty: (each) => Stream.zipLatestAll(...Array.map(each, TxSubscriptionRef.changesStream)) })),
                    Stream.map(Array.map((slot) => Context.get(slot.state, reference))),
                ),
            persist: Effect.fnUntraced(function* <A, RD, RE>(stored: string, reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) {
                const codec = Schema.toCodecJson(schema);
                const [context, rows] = yield* Effect.all([Effect.context<RD | RE>(), TxSubscriptionRef.get(state.live)]);
                yield* Ref.update(
                    state.persisted,
                    Record.set(stored, (held: Context.Context<never>) => held.pipe(Context.get(reference), Schema.encodeEffect(codec), Effect.provideContext(context), Effect.orDie)),
                );
                const snapshots = yield* Effect.all(Record.map(rows, TxSubscriptionRef.get));
                const decoded = yield* Effect.all(
                    Record.map(
                        Record.filterMap(snapshots, (slot) => Result.fromOption(Record.get(slot.pending, stored), Function.constVoid)),
                        (json) =>
                            Schema.decodeEffect(codec)(json).pipe(
                                Effect.provideContext(context),
                                Effect.matchEffect({ onFailure: (error) => Effect.logWarning('stored handle state undecodable, default kept', error).pipe(Effect.annotateLogs({ key: stored }), Effect.as(Option.none<A>())), onSuccess: Effect.succeedSome }),
                            ),
                    ),
                );
                yield* Effect.all(
                    Record.collect(Record.intersection(rows, decoded, Tuple.make), (_, [row, value]) =>
                        TxSubscriptionRef.update(row, (slot): HandleState => ({
                            ...slot,
                            pending: Record.remove(slot.pending, stored),
                            state: Option.match(value, { onNone: () => slot.state, onSome: (parsed) => Context.add(slot.state, reference, parsed) }),
                        })),
                    ),
                    { concurrency: 'unbounded', discard: true },
                );
            }),
            drain: Effect.gen(function* () {
                yield* Deferred.succeed(state.draining, undefined);
                const slots = yield* Effect.all(Record.map(yield* TxSubscriptionRef.get(state.live), TxSubscriptionRef.get));
                yield* Fiber.interruptAll(Record.values(slots).flatMap(({ running }) => running.map(Struct.get('fiber'))));
            }),
            notifyListChanged: Effect.gen(function* () {
                const current = yield* Effect.all({
                    tools: Effect.all(Record.fromIterableWith(state.server.tools, ({ tool, annotations }) => [tool.name, Context.get(annotations, Server.Visibility)])),
                    resources: Effect.all({
                        ...Record.fromIterableWith(state.server.resources, ({ resource, annotations }) => [resource.uri, Context.get(annotations, Server.Visibility)]),
                        ...Record.fromIterableWith(state.server.resourceTemplates, ({ template, annotations }) => [template.uriTemplate, Context.get(annotations, Server.Visibility)]),
                    }),
                    prompts: Effect.all(Record.fromIterableWith(state.server.prompts, ({ prompt, annotations }) => [prompt.name, Context.get(annotations, Server.Visibility)])),
                });
                const before = yield* Ref.getAndSet(state.visibilitySnapshot, current);
                yield* Effect.forEach(
                    Array.filter(Record.keys(current), (kind) => Record.some(Record.intersection(current[kind], before[kind], Boolean.xor), Function.identity)),
                    (kind) => state.server.notifications[`notifications/${kind}/list_changed`]({}),
                    { discard: true },
                );
            }),
            bind: issueHandle(state).pipe(
                Effect.map(({ id }) => ({ handle: id })),
                Effect.scoped,
            ),
            poll: Effect.fnUntraced(function* (handle: string, { after, wait, rows, idle }: Parameters<Server['Service']['poll']>[1]) {
                const { id, row } = yield* findHandle(state, handle);
                const turn = yield* TxSubscriptionRef.modify(row, (slot): [number, HandleState] => [
                    slot.polls + 1,
                    {
                        ...slot,
                        polls: slot.polls + 1,
                        ...Array.match(slot.handed, {
                            onEmpty: () => ({}),
                            onNonEmpty: (handed) => ({ handed: [], notices: Array.lastNonEmpty(handed).sequence === after ? slot.notices : Array.sortWith([...handed, ...slot.notices], Struct.get('sequence'), Number.Order) }),
                        }),
                    },
                ]);
                const taken = Effect.tx(
                    Effect.gen(function* () {
                        const [known, slot] = yield* Effect.all([TxSubscriptionRef.get(state.live), TxSubscriptionRef.get(row)]);
                        if (!Record.has(known, id)) {
                            return yield* new Cause.NoSuchElementError();
                        }
                        const notices = slot.inProgress > 0 || slot.polls !== turn ? [] : Array.filter(slot.notices, (each) => (idle ? each.wake : each.push));
                        const next: HandleState = Array.isReadonlyArrayEmpty(notices) ? slot : { ...slot, handed: notices, notices: Array.difference(slot.notices, notices) };
                        return next === slot && slot.polls === turn && slot.rows.revision <= rows ? yield* Effect.txRetry : yield* row.pipe(TxSubscriptionRef.set(next), Effect.as({ notices, rows: slot.rows }));
                    }),
                );
                const unanswered = row.pipe(
                    TxSubscriptionRef.get,
                    Effect.map((slot) => ({ notices: [], rows: slot.rows })),
                );
                return yield* taken.pipe(Effect.timeoutOrElse({ duration: wait, orElse: () => unanswered }), Effect.raceFirst(state.draining.pipe(Deferred.await, Effect.andThen(unanswered))));
            }, Effect.scoped),
            press: Effect.fnUntraced(function* (handle: string, pressed: string) {
                const { row } = yield* findHandle(state, handle);
                const [slot, sources] = yield* Effect.all([TxSubscriptionRef.get(row), Ref.get(state.pressers)]);
                if (!slot.rows.items.some((item) => item.key === pressed)) {
                    return yield* new Cause.NoSuchElementError();
                }
                return yield* Effect.forEach(sources, (run) => Effect.flip(run(pressed))).pipe(
                    Effect.flip,
                    Effect.mapError((misses) => McpSchema.InternalError.make({ message: `row ${pressed}: press unanswered`, data: misses })),
                );
            }, Effect.scoped),
            release: (handle) => releaseHandle(state, handle),
        });
        const served = McpServer.McpServer.of({
            ...state.server,
            addTool: (options) =>
                visibilityServices(state, { [ATTR_GEN_AI_TOOL_NAME]: options.tool.name }, options).pipe(
                    Effect.flatMap((services) =>
                        state.server.addTool({
                            ...options,
                            tool: exposeTool(state)(options.tool),
                            handle: (payload: Record.ReadonlyRecord<string, unknown>) => runToolCall(state, { tool: options.tool.name, payload, invoke: (args) => Effect.catchTag(options.handle(args), 'InvalidParams', invalidParamsResult) }),
                            services,
                        }),
                    ),
                    Effect.when(admitTool(state)(options.tool)),
                    Effect.asVoid,
                ),
            addToolSource: (options) =>
                state.server.addToolSource({
                    ...options,
                    list: Effect.flatMap(options.list, (tools) => Effect.map(Effect.filter(tools, admitTool(state)), Array.map(exposeTool(state)))),
                    call: (name, payload) => runToolCall(state, { tool: name, payload, invoke: (args) => Effect.catchTag(options.call(name, args), 'InvalidParams', invalidParamsResult) }),
                }),
            addResource: (options) => Effect.flatMap(visibilityServices(state, { [ATTR_MCP_RESOURCE_URI]: options.resource.uri }, options), (services) => state.server.addResource({ ...options, services })),
            addResourceTemplate: (options) => Effect.flatMap(visibilityServices(state, { [ATTR_MCP_RESOURCE_URI]: options.template.uriTemplate }, options), (services) => state.server.addResourceTemplate({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
            addPrompt: (options) => Effect.flatMap(visibilityServices(state, { [ATTR_GEN_AI_PROMPT_NAME]: options.prompt.name }, options), (services) => state.server.addPrompt({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
        });
        return Context.make(McpServer.McpServer, served).pipe(Context.add(Server, service), Context.add(Server.Implementation, state.implementation));
    }, Layer.effectContext);
    static readonly layerStdio = <E, R>(manifest: Parameters<typeof buildServerOptions>[0], settings: Parameters<typeof buildServerOptions>[1], app: Layer.Layer<never, E, R>) =>
        buildServerOptions(manifest, settings, app).pipe(Effect.map(Struct.get('options')), Effect.map(McpServer.layerStdio), Layer.unwrap, Layer.provideMerge(McpServer.McpServer.layer));
    static readonly layerHttp = <E, R>(manifest: Parameters<typeof buildServerOptions>[0], { address, hosts, ...settings }: Parameters<typeof buildServerOptions>[1] & { readonly address: Host.HostPort; readonly hosts: readonly string[] }, app: Layer.Layer<never, E, R>) => {
        const [names, bound] = [['localhost', ...Array.map(NetAddress.loopbackAddresses, NetAddress.formatUrlHost)], Host.formatHostPort(address)];
        const allowedOrigins = Array.cartesianWith(['http', 'https'], [...hosts, ...Array.map([...hosts, ...names], (name) => `${name}:${address.port}`), bound], (scheme, host) => `${scheme}://${host}`);
        const transport = buildServerOptions(manifest, settings, app).pipe(
            Effect.map(({ options, served }) =>
                Layer.merge(
                    McpServer.layerHttp({ ...options, path: '/', allowSessionTermination: true, allowedOrigins }),
                    HttpApiBuilder.layer(HandlesApi).pipe(
                        Layer.provide(
                            HttpApiBuilder.group(HandlesApi, 'handles', (handlers) =>
                                handlers.handleAll({
                                    bind: () => served.bind,
                                    poll: ({ params, query }) => Effect.mapError(served.poll(params.handle, query), notFoundError),
                                    press: ({ params }) =>
                                        served.press(params.handle, params.key).pipe(
                                            Effect.tapErrorTag('InternalError', Effect.logWarning),
                                            Effect.mapError((error) => (Schema.is(McpSchema.InternalError)(error) ? HttpApiError.ServiceUnavailable.make() : HttpApiError.NotFound.make())),
                                        ),
                                    release: ({ params }) => Effect.mapError(served.release(params.handle), notFoundError),
                                }),
                            ),
                        ),
                    ),
                ),
            ),
            Layer.unwrap,
        );
        return Layer.merge(
            transport.pipe(Layer.provideMerge(McpServer.McpServer.layer)),
            HttpRouter.middleware(
                (next) =>
                    OriginPolicy.make({ hosts: [...hosts, ...names, bound] })
                        .checkAuthority()
                        .pipe(
                            Effect.andThen(next),
                            Effect.catchTag('HttpSecurityError', (error) => Effect.succeed(Problem.fromHttpSecurityError(error))),
                        ),
                { global: true },
            ),
        );
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIDDLEWARE]

const operationMetrics = OperationMetrics.make({
    duration: {
        name: METRIC_MCP_SERVER_OPERATION_DURATION,
        description: 'MCP request or notification duration as observed on the receiver from the time it was received until the result or ack is sent.',
    },
    exitAttributes: Exit.match({
        onSuccess: (value) => (isErrorResult(value) ? { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER } : {}),
        onFailure: (cause) => ({
            [ATTR_ERROR_TYPE]: cause.pipe(Cause.findErrorOption, Option.filter(isCodedError), Option.match({ onNone: () => OperationMetrics.errorType(cause), onSome: ({ code }) => `${code}` })),
        }),
    }),
});
const operations: Readonly<Partial<Record<McpServer.MiddlewareMethod, (target: string) => Readonly<Record<string, string>>>>> = {
    'tools/call': (target) => ({ [ATTR_GEN_AI_TOOL_NAME]: target, [ATTR_GEN_AI_OPERATION_NAME]: GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL }),
    'resources/read': (target) => ({ [ATTR_MCP_RESOURCE_URI]: target }),
    'prompts/get': (target) => ({ [ATTR_GEN_AI_PROMPT_NAME]: target }),
    'completion/complete': () => ({}),
};
const handleMiddleware = McpServer.middleware<{ provides: Handle }>()((effect) => Effect.provideService(effect, Handle, handleState));
const metricsMiddleware = McpServer.middleware(
    (effect, { method, target }) =>
        UndefinedOr.match(operations[method], {
            onUndefined: () => effect,
            onDefined: (attributing) => operationMetrics.measure(effect, { [ATTR_MCP_METHOD_NAME]: method, ...attributing(target) }),
        }),
    { global: true },
);
const rankCompletions =
    <C, R>(complete: (input: string, context: C) => Effect.Effect<McpSchema.CompleteResult, McpSchema.InternalError, R>) =>
    (input: string, context: C) =>
        Effect.map(complete(input, context), ({ completion: { values }, ...rest }) => {
            const ordered = Query.default.index(values, Array.of).rank(input);
            return McpSchema.CompleteResult.make({ ...rest, completion: { values: ordered, total: ordered.length } });
        });
const notFoundError = () => HttpApiError.NotFound.make();
const buildServerOptions = Effect.fnUntraced(function* <E, R>(
    manifest: { readonly name: Effect.Success<ReturnType<typeof Server.scheme>> } & Pick<Parameters<typeof McpServer.layerHttp>[0], 'version' | 'description' | 'websiteUrl' | 'icons' | 'extensions' | 'cacheHints'>,
    { instructions, ...settings }: Omit<Parameters<typeof Server.layer>[0], 'implementation'> & { readonly instructions: readonly string[] },
    app: Layer.Layer<never, E, R>,
) {
    const server = yield* McpServer.McpServer;
    const built = yield* app.pipe(Layer.provideMerge(Server.layer({ implementation: Struct.pick(manifest, ['name', 'version', 'description', 'websiteUrl', 'icons']), ...settings })), Layer.build);
    const served = Context.get(built, Server);
    yield* Effect.addFinalizer(() => served.drain);
    const shown = yield* Effect.filter([...server.tools, ...server.resources, ...server.resourceTemplates, ...server.prompts], ({ annotations }) => Context.get(annotations, Server.Visibility));
    return { options: { ...manifest, protocols: Server.protocols, instructions: Array.dedupe([...instructions, ...Array.flatMap(shown, ({ annotations }) => Context.get(annotations, Server.Instructions))]).join('\n') }, served };
});

// --- [STATE_TRANSITIONS]

const textBlock = (text: string) => McpSchema.TextContent.make({ text });
const invalidParamsResult = ({ message }: McpSchema.InvalidParams) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [textBlock(message)] }));
const applyRoute =
    ({ limit, sequence, routed, woken }: { readonly limit: number; readonly sequence: number; readonly routed: Routed; readonly woken: boolean }) =>
    (slot: HandleState): HandleState =>
        Option.match(routed, {
            onNone: () => slot,
            onSome: ({ notice, row, state = slot.state }) => {
                const items =
                    row === undefined
                        ? slot.rows.items
                        : RowChange.$match(row, {
                              Shown: ({ row: shown }) => (slot.rows.items.some((item) => item.key === shown.key) ? Array.map(slot.rows.items, (item) => (item.key === shown.key ? shown : item)) : [...slot.rows.items, shown]),
                              Cleared: ({ key }) => Array.filter(slot.rows.items, (item) => item.key !== key),
                          });
                const rows = sameRows(items, slot.rows.items) ? slot.rows : { revision: slot.rows.revision + 1, items };
                const merged =
                    notice === undefined
                        ? slot.notices
                        : Array.sortWith(
                              [
                                  ...Array.filter(slot.notices, (each) => !Option.exists(each.key, (held) => held === notice.key)),
                                  HandlesApi.Notice.make({ sequence, event: notice.event, push: notice.push, wake: notice.push && (woken || Array.isReadonlyArrayNonEmpty(slot.running)), key: Option.fromUndefinedOr(notice.key) }),
                              ],
                              (each: typeof HandlesApi.Notice.Type) => each.sequence,
                              Number.Order,
                          );
                const gone = Number.max(merged.length - limit, 0);
                return state === slot.state && rows === slot.rows && merged === slot.notices ? slot : { ...slot, state, rows, dropped: slot.dropped + gone, notices: Array.drop(merged, gone) };
            },
        });
const flushHeld = (slot: HandleState): HandleState => (slot.inProgress > 1 ? slot : slot.held.reduce<HandleState>((next, step) => step(next), { ...slot, held: [] }));
const removeRunning =
    (call: number) =>
    (slot: HandleState): HandleState => ({ ...slot, running: Array.filter(slot.running, (each) => each.call !== call) });
const recordCompletion =
    ({ limit, sequence, call, tool, exit }: Pick<RunningCall, 'call' | 'tool'> & { readonly limit: number; readonly sequence: number; readonly exit: CallExit }) =>
    (slot: HandleState): HandleState => {
        const { fields, blocks } = Exit.match(exit, {
            onSuccess: (result) => {
                if (isInputRequired(result)) {
                    return { fields: { inputRequired: true }, blocks: [] };
                }
                const [text, rest] = Array.partition(result.content, (block) => (block.type === 'text' ? Result.succeed(block.text) : Result.fail(block)));
                return { fields: { isError: result.isError === true, ...(isJsonObject(result.structuredContent) ? { result: result.structuredContent } : { text }) }, blocks: rest };
            },
            onFailure: (cause) => ({ fields: Cause.hasInterruptsOnly(cause) ? { interrupted: true } : { isError: true, text: Cause.prettyErrors(cause).map((error) => Formatter.format(error)) }, blocks: [] }),
        });
        return applyRoute({ limit, sequence, routed: Option.some({ notice: { event: { finished: { call, tool, ...fields } }, push: true } }), woken: true })({ ...removeRunning(call)(slot), blocks: [...slot.blocks, ...blocks] });
    };
const endCall = (state: ServerState, { row, callEnd }: { readonly row: TxSubscriptionRef.TxSubscriptionRef<HandleState>; readonly callEnd: TxRef.TxRef<CallEnd> }, change: Partial<CallEnd>) =>
    Effect.tx(
        Effect.gen(function* () {
            const before = yield* TxRef.get(callEnd);
            const after = { ...before, ...change };
            yield* TxRef.set(callEnd, after);
            const completed = Option.filter(Option.all({ exit: after.exit, own: after.detached }), () => Option.isNone(before.exit) || Option.isNone(before.detached));
            if (Option.isSome(completed)) {
                const { exit, own } = completed.value;
                if (Exit.isFailure(exit) && exit.cause.pipe(Cause.findErrorOption, Option.exists(Cause.isNoSuchElementError))) {
                    yield* TxSubscriptionRef.update(row, removeRunning(own.call));
                    return;
                }
                const sequence = yield* state.nextSequence;
                yield* TxSubscriptionRef.update(row, recordCompletion({ limit: state.limit, sequence, call: own.call, tool: own.tool, exit }));
                return;
            }
            if (Option.isSome(after.detached) && Option.isNone(after.exit)) {
                const own = after.detached.value;
                yield* TxSubscriptionRef.update(row, (slot) => (slot.running.includes(own) ? slot : { ...slot, running: [...slot.running, own] }));
            }
        }),
    );

// --- [SERVER_LIFECYCLE]

const openServerState = Effect.fnUntraced(function* ({
    implementation,
    retention,
    limit,
    within,
    state,
    draining,
}: {
    readonly implementation: McpSchema.Implementation & { readonly name: Effect.Success<ReturnType<typeof Server.scheme>> };
    readonly retention: Duration.Duration;
    readonly limit: number;
    readonly within: Duration.Duration;
    readonly state?: string;
    readonly draining?: Deferred.Deferred<void>;
}) {
    const [server, scope, live, random, crypto, signal, persisted, pressers, visibilitySnapshot] = yield* Effect.all([
        McpServer.McpServer,
        Effect.scope,
        TxSubscriptionRef.make<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<HandleState>>>({}),
        SecureRandom.SecureRandom,
        Effect.context<Aead.Aead | SecureRandom.SecureRandom>(),
        UndefinedOr.match(draining, { onUndefined: () => Deferred.make<void>(), onDefined: Effect.succeed }),
        Ref.make(Record.empty<string, (held: Context.Context<never>) => Effect.Effect<Schema.Json>>()),
        Ref.make<readonly ((key: string) => Effect.Effect<void, Error>)[]>([]),
        Ref.make<Record.ReadonlyRecord<'tools' | 'resources' | 'prompts', Record.ReadonlyRecord<string, boolean>>>({ tools: {}, resources: {}, prompts: {} }),
    ]);
    const handles = yield* RcMap.make({
        lookup: Effect.fnUntraced(function* (id: string) {
            const [row, fibers] = yield* Effect.all([TxSubscriptionRef.make(EMPTY_HANDLE), FiberSet.make()]);
            yield* Effect.acquireRelease(TxSubscriptionRef.update(live, Record.set(id, row)), () => TxSubscriptionRef.update(live, Record.remove(id)));
            return { id, row, fibers };
        }),
        idleTimeToLive: retention,
    });
    const store = yield* Option.match(yield* Effect.serviceOption(HandleStore), {
        onSome: (provider) => provider.open({ scheme: implementation.name, folder: state }),
        onNone: () =>
            Jwk.generateSecret('dir').pipe(
                Effect.orDie,
                Effect.map((secret) => ({ secret, sequence: 0, entries: Array.empty<{ readonly handle: string; readonly body: HandleRecord }>(), sync: () => Effect.void })),
            ),
    });
    const sequence = yield* TxRef.make(store.sequence);
    const interrupted = yield* Effect.forEach(store.entries, ({ handle, body }) =>
        RcMap.get(handles, handle).pipe(
            Effect.tap(({ row }) => TxSubscriptionRef.update(row, (slot) => ({ ...slot, ...Struct.pick(body, COPIED_FIELDS), pending: body.state }))),
            Effect.map(({ row }) => Array.map(body.running, (each) => ({ ...each, row }))),
            Effect.scoped,
        ),
    );
    yield* store.sync({
        live,
        sequence,
        unchanged: (before: HandleState | undefined, slot: HandleState) => STORED_FIELDS.every((field) => slot[field] === before?.[field]),
        encode: Effect.fnUntraced(function* (slot: HandleState) {
            const held = yield* Effect.all(Record.map(yield* Ref.get(persisted), Function.apply(slot.state)));
            return { ...Struct.pick(slot, COPIED_FIELDS), state: { ...slot.pending, ...held }, running: Array.map(slot.running, Struct.pick(['call', 'tool'])) };
        }),
    });
    const nextSequence = TxRef.modify(sequence, (count) => [count + 1, count + 1]);
    yield* Effect.forEach(
        Array.flatten(interrupted),
        ({ row, ...running }) =>
            nextSequence.pipe(
                Effect.flatMap((at) => TxSubscriptionRef.update(row, recordCompletion({ limit, sequence: at, ...running, exit: Exit.interrupt() }))),
                Effect.tx,
            ),
        { discard: true },
    );
    const key = yield* Effect.orDie(Jwk.importSecret(store.secret, 'dir'));
    yield* Layer.build(metricsMiddleware);
    const retentionText = Duration.format(retention);
    const handleArgument = Schema.Struct({ handle: Schema.optionalKey(Schema.String.annotate({ description: `Handle a result gave, omit to start one; a handle idle for ${retentionText} ends` })) });
    const handleProperties = Record.map(handleArgument.fields, (field) => Schema.toJsonSchemaDocument(field).schema);
    return { implementation, limit, within, retentionText, server, scope, live, handles, nextSequence, random, crypto, key, draining: signal, persisted, pressers, visibilitySnapshot, handleArgument, handleProperties };
});
const findHandle = (state: ServerState, known: string) => state.handles.pipe(RcMap.getOption(known), Effect.flatMap(Effect.fromOption));
const issueHandle = (state: ServerState) => Effect.flatMap(state.random.uuidV7(), (id) => RcMap.get(state.handles, id));
const releaseHandle = (state: ServerState, handle: string) =>
    TxSubscriptionRef.modify(state.live, (rows) => (Record.has(rows, handle) ? [true, Record.remove(rows, handle)] : [false, rows])).pipe(
        Effect.filterOrFail(Function.identity, () => new Cause.NoSuchElementError()),
        Effect.andThen(RcMap.invalidate(state.handles, handle)),
    );
const visibilityServices = Effect.fnUntraced(function* (state: ServerState, subject: Readonly<Record<string, string>>, { annotations, services = Context.empty() }: Pick<Parameters<McpServer.McpServer['Service']['addResource']>[0], 'annotations' | 'services'>) {
    const check = annotations.pipe(
        Context.get(Server.Visibility),
        Effect.tapCause((cause) => Effect.annotateLogs(Effect.logError('visibility check failed', cause), subject)),
        Server.orInternalError,
    );
    return Context.merge(services, yield* Layer.buildWithScope(McpServer.visibility(() => check).layer, state.scope));
});
const exposeTool = (state: ServerState) => (tool: McpSchema.Tool) =>
    McpSchema.Tool.make({
        ...tool,
        inputSchema: { ...tool.inputSchema, properties: { ...tool.inputSchema.properties, ...state.handleProperties } },
        ...(isToolJson(tool.outputSchema)
            ? {
                  outputSchema: {
                      ...Struct.omit(tool.outputSchema, ['required']),
                      properties: { ...LEADING_PROPERTIES, ...tool.outputSchema.properties },
                      ...(Array.isReadonlyArrayNonEmpty(tool.outputSchema.required ?? []) ? { anyOf: [{ required: tool.outputSchema.required }, { required: ['early'] satisfies (keyof typeof Leading.fields)[] }] } : {}),
                  },
              }
            : {}),
    });
const admitTool = (state: ServerState) => (tool: McpSchema.Tool) => {
    const reserved = [...Array.intersection(Record.keys(state.handleProperties), Record.keys(tool.inputSchema.properties ?? {})), ...Array.intersection(Record.keys(LEADING_PROPERTIES), isToolJson(tool.outputSchema) ? Record.keys(tool.outputSchema.properties ?? {}) : [])];
    return Array.isReadonlyArrayNonEmpty(reserved) ? Effect.logError(`unregistered, server adds ${reserved.join(', ')} to every tool`).pipe(Effect.annotateLogs({ [ATTR_GEN_AI_TOOL_NAME]: tool.name }), Effect.as(false)) : Effect.succeed(true);
};
const runToolCall = <E extends McpSchema.InternalError | Cause.NoSuchElementError>(
    state: ServerState,
    { tool, payload, invoke }: { readonly tool: string; readonly payload: Record.ReadonlyRecord<string, unknown>; readonly invoke: (args: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<CallOutcome, E, McpSchema.McpRequestContext> },
): Effect.Effect<CallOutcome, E, McpSchema.McpRequestContext> =>
    Effect.gen(function* () {
        const [argument, request] = yield* Effect.all([Effect.mapError(Schema.decodeEffect(state.handleArgument)(payload), ({ issue }) => ToolCall.invalidParams(issue)), McpSchema.McpRequestContext]);
        const resumed = yield* Option.fromUndefinedOr(request.requestState).pipe(
            Option.map((sealed) =>
                Jwt.decrypt(ResumedState, sealed, state.key, { audience: tool }).pipe(Effect.mapBoth({ onFailure: () => McpSchema.InvalidParams.make({ message: 'requestState: not issued for this tool here, call again without it' }), onSuccess: Struct.get('claims') }), Effect.provideContext(state.crypto)),
            ),
            Effect.transposeOption,
        );
        const wanted = Option.firstSomeOf([Option.map(resumed, Struct.get('handle')), Option.fromUndefinedOr(argument.handle)]);
        const { id, row, fibers } = yield* Option.match(wanted, {
            onNone: () => issueHandle(state),
            onSome: (known) => Effect.mapError(findHandle(state, known), () => McpSchema.InvalidParams.make({ message: `handle ${known}: ${isUuidV7(known) ? `expired after ${state.retentionText} idle` : 'not issued here'}, omit handle for a new one` })),
        });
        const issued = Option.liftPredicate(id, () => Option.isNone(wanted) || Option.exists(resumed, Struct.get('issued')));
        const call = yield* Effect.acquireRelease(
            TxSubscriptionRef.modify(row, (slot): [number, HandleState] => [slot.calls + 1, { ...slot, calls: slot.calls + 1, inProgress: slot.inProgress + 1 }]),
            () => TxSubscriptionRef.update(row, (slot) => ({ ...flushHeld(slot), inProgress: slot.inProgress - 1 })),
        );
        const [blocks, asked, pace, early, callEnd] = yield* Effect.all([
            Ref.make(Array.empty<McpSchema.ContentBlock>()),
            Deferred.make<McpSchema.InputRequired>(),
            SubscriptionRef.make({ last: -1, offset: 0 }),
            SubscriptionRef.make(Array.empty<Stream.Stream<Schema.Json>>()),
            TxRef.make<CallEnd>({ exit: Option.none(), detached: Option.none() }),
        ]);
        const token = Schema.decodeUnknownOption(McpSchema.ProgressToken)(request.requestMetadata?.progressToken);
        const ends = SubscriptionRef.changes(early).pipe(Stream.switchMap((streams) => Stream.mergeAll(streams, { concurrency: 'unbounded' })));
        const notify = (report: Parameters<(typeof ToolCall)['Service']['progress']>[0]) =>
            token.pipe(
                Option.map((progressToken) => state.server.notifications['notifications/progress']({ progressToken, ...report })),
                Effect.transposeOption,
                Effect.asVoid,
            );
        const tick = SubscriptionRef.updateAndGet(pace, Struct.evolve({ last: Number.increment, offset: Number.increment })).pipe(Effect.flatMap(({ last }) => notify({ progress: last })));
        const keepAlive = Option.match(token, { onNone: () => Stream.empty, onSome: () => pace.pipe(SubscriptionRef.changes, Stream.debounce(Duration.minutes(1)), Stream.mapEffect(Function.constant(tick)), Stream.drain) });
        const ended = Stream.runHead(Stream.mergeAll([Stream.map(ends, Option.some), Effect.sleep(state.within).pipe(Effect.as(Option.none<Schema.Json>()), Stream.fromEffect), keepAlive], { concurrency: 'unbounded' }));
        const awaitRunning = row.pipe(
            TxSubscriptionRef.get,
            Effect.map(({ running }) => Array.filter(running, (each) => each.call < call)),
            Effect.flatMap(Effect.forEach((each) => each.fiber.pipe(Fiber.await, Effect.raceFirst(Stream.runHead(each.ends))), { concurrency: 'unbounded', discard: true })),
        );
        const answer = Effect.zipWith(invoke(Record.remove(payload, 'handle')), Ref.get(blocks), (outcome, more) => (isInputRequired(outcome) ? outcome : McpSchema.CallToolResult.make({ ...outcome, content: [...outcome.content, ...more] }))).pipe(
            Effect.raceFirst(Deferred.await(asked)),
            Effect.provideService(ToolCall, {
                add: (block) => Ref.update(blocks, Array.append(block)),
                progress: (report) => SubscriptionRef.modify(pace, ({ offset }) => [Struct.evolve(report, { progress: Number.sum(offset), total: UndefinedOr.map(Number.sum(offset)) }), { last: report.progress + offset, offset }]).pipe(Effect.flatMap(notify)),
                input: (required) => asked.pipe(Deferred.succeed(required), Effect.andThen(Effect.never)),
                returnEarly: (stream) => SubscriptionRef.update(early, Array.append(stream)),
                awaitRunning,
                call,
            }),
            Effect.provideService(CurrentHandle, Option.some(row)),
            Effect.updateService(McpSchema.McpRequestContext, (context) => ({ ...context, requestState: resumed.pipe(Option.flatMap(Struct.get('state')), Option.getOrUndefined) })),
            Effect.scoped,
        );
        const fiber = yield* answer.pipe(
            Effect.onExit((exit) => endCall(state, { row, callEnd }, { exit: Option.some(exit) })),
            FiberSet.run(fibers),
        );
        const started: RunningCall = { call, tool, fiber, ends };
        const detach = endCall(state, { row, callEnd }, { detached: Option.some(started) });
        yield* Effect.addFinalizer((exit) => Effect.andThen(detach, fiber.pipe(Fiber.interrupt, Effect.when(Deferred.isDone(state.draining)))).pipe(Effect.when(exit.pipe(Exit.hasInterrupts, Effect.succeed)), Effect.asVoid));
        const returned = yield* Fiber.await(fiber).pipe(Effect.as(Option.none<Option.Option<Schema.Json>>()), Effect.raceFirst(Effect.filterOrElse(ended, Option.isSome, () => Effect.never)), Effect.interruptible);
        yield* Effect.when(detach, Effect.succeed(Option.isSome(returned)));
        const outcome = yield* Option.match(returned, {
            onNone: () =>
                Fiber.join(fiber).pipe(
                    Effect.tapError((error) =>
                        wanted.pipe(
                            Option.match({
                                onNone: () => releaseHandle(state, id).pipe(Effect.ignore),
                                onSome: () => TxSubscriptionRef.update(row, (slot) => ({ ...slot, calls: Math.max(slot.calls - 1, 0) })),
                            }),
                            Effect.when(Effect.succeed(Cause.isNoSuchElementError(error))),
                        ),
                    ),
                ),
            onSome: () => Effect.succeed(McpSchema.CallToolResult.make({ content: [], structuredContent: {} })),
        });
        if (isInputRequired(outcome)) {
            const sealed = yield* Jwt.encrypt(ResumedState, { handle: id, issued: Option.isSome(issued), state: Option.fromUndefinedOr(outcome.requestState), aud: tool }, state.key).pipe(Effect.provideContext(state.crypto), Effect.orDie);
            return McpSchema.InputRequired.make({ inputRequests: outcome.inputRequests, requestState: Redacted.value(sealed) });
        }
        const taken = yield* TxSubscriptionRef.modify(row, (held) => {
            const slot = flushHeld(held);
            return Tuple.make(Struct.pick(slot, ['dropped', 'notices', 'blocks', 'running']), { ...slot, dropped: 0, notices: [], blocks: [] });
        });
        const leading = Record.getSomes<string, Schema.Json>({
            handle: issued,
            dropped: Option.liftPredicate(taken.dropped, Number.isGreaterThan(0)),
            notices: Option.liftPredicate(Array.map(taken.notices, Struct.get('event')), Array.isReadonlyArrayNonEmpty),
            early: Option.map(returned, (reason) => ({ call, tool, ...Option.match(reason, { onNone: () => ({}), onSome: (value) => ({ ended: value }) }) })),
            pending: Option.liftPredicate(
                Array.filter(taken.running, (each) => each !== started),
                Array.isReadonlyArrayNonEmpty,
            ).pipe(Option.map(Array.map(Struct.pick(['call', 'tool'])))),
        });
        if (!isJsonObject(outcome.structuredContent)) {
            return McpSchema.CallToolResult.make({ ...outcome, content: [...(Record.isEmptyReadonlyRecord(leading) ? [] : [textBlock(Formatter.formatJson(leading))]), ...outcome.content, ...taken.blocks] });
        }
        const mirror = Formatter.formatJson(outcome.structuredContent);
        const merged = { ...leading, ...outcome.structuredContent };
        return McpSchema.CallToolResult.make({ ...outcome, structuredContent: merged, content: [textBlock(Formatter.formatJson(merged)), ...outcome.content.filter((block) => block.type !== 'text' || block.text !== mirror), ...taken.blocks] });
    }).pipe(Effect.catchIf(isInvalidParams, invalidParamsResult), Effect.uninterruptible, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Server };
