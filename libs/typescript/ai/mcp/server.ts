import { ATTR_ERROR_TYPE, ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import {
    ATTR_GEN_AI_OPERATION_NAME,
    ATTR_GEN_AI_PROMPT_NAME,
    ATTR_GEN_AI_TOOL_NAME,
    ATTR_MCP_METHOD_NAME,
    ATTR_MCP_RESOURCE_URI,
    GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL,
    MCP_METHOD_NAME_VALUE_COMPLETION_COMPLETE,
    MCP_METHOD_NAME_VALUE_PROMPTS_GET,
    MCP_METHOD_NAME_VALUE_RESOURCES_READ,
    MCP_METHOD_NAME_VALUE_TOOLS_CALL,
    METRIC_MCP_SERVER_OPERATION_DURATION,
} from '@opentelemetry/semantic-conventions/incubating';
import { Column } from '@rasm/database/schema/column';
import { Problem } from '@rasm/http/message/problem';
import { OriginPolicy } from '@rasm/http/policy/origin';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Instrument } from '@rasm/metrics/measurement/instrument';
import { Operation } from '@rasm/metrics/measurement/operation';
import { Query } from '@rasm/search/query';
import { Array, Boolean, Cause, Context, Deferred, Duration, Effect, Exit, Fiber, FiberSet, Formatter, Function, Layer, Match, Number, Option, Order, RcMap, Record, Redacted, Ref, Result, Schema, type Scope, Stream, Struct, SubscriptionRef, Tuple, TxRef, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpProtocol, McpSchema, McpServer } from 'effect/ai';
import { type Aead, SecureRandom } from 'effect/crypto';
import { HttpRouter, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { Jwk, Jwt } from 'effect/jose';
import { Host, NetAddress } from 'effect/net';
import { type RpcMessage, RpcSerialization } from 'effect/rpc';
import { ToolCall } from '#/protocol/tool-call';

// --- [TYPES] ---------------------------------------------------------------------------

type CallOutcome = McpSchema.CallToolResult | McpSchema.InputRequired;
type CallExit = Exit.Exit<CallOutcome, McpSchema.InternalError | Cause.NoSuchElementError>;
type RunningCall = HandleRecord['running'][number] & { readonly fiber: Fiber.Fiber<CallOutcome, McpSchema.InternalError | Cause.NoSuchElementError>; readonly ends: Stream.Stream<Schema.Json> };
type HandleState = Pick<HandleRecord, (typeof COPIED_FIELDS)[number]> & {
    readonly state: Context.Context<never>;
    readonly pending: Record.ReadonlyRecord<string, Schema.Json>;
    readonly held: readonly ((slot: HandleState) => HandleState)[];
    readonly blocks: readonly McpSchema.ContentBlock[];
    readonly inProgress: number;
    readonly running: readonly RunningCall[];
};
interface CallEnd {
    readonly exit: Option.Option<CallExit>;
    readonly detached: Option.Option<RunningCall>;
}
type Routed = Option.Option<{ readonly notice?: Pick<Notice, 'event'> & { readonly key?: string }; readonly state?: Context.Context<never> }>;
type ServerState = Effect.Success<ReturnType<typeof openServerState>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RunningEntry = Schema.Struct({ call: Schema.Natural, tool: Schema.String });
const RunningList = Schema.Array(RunningEntry);
class Notice extends Schema.Opaque<Notice>()(Schema.Struct({ sequence: Schema.Natural, event: Schema.Json, key: Schema.OptionFromOptionalKey(Schema.String) })) {}
class HandleRecord extends Schema.Opaque<HandleRecord>()(
    Schema.Struct({
        state: Schema.JsonObject.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        dropped: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        notices: Schema.Array(Notice).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        calls: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        running: RunningList.pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
) {}
const EMPTY_HANDLE: HandleState = { state: Context.empty(), pending: {}, dropped: 0, held: [], notices: [], blocks: [], calls: 0, inProgress: 0, running: [] };
const STORED_FIELDS = [...Struct.keys(HandleRecord.fields), 'pending'] as const;
const COPIED_FIELDS = Struct.keys(Struct.omit(HandleRecord.fields, ['state', 'running']));
const Instructions = Context.Reference<readonly string[]>('@rasm/mcp/server/Instructions', { defaultValue: () => [] });
const Visibility = Context.Reference<Effect.Effect<boolean, Error>>('@rasm/mcp/server/Visibility', { defaultValue: () => Effect.succeed(true) });
const orInternalError = Effect.mapError(({ message }: Error) => McpSchema.InternalError.make({ message }));
const DEFAULT_MAX_METRIC_TARGETS = 256;
const DEFAULT_DURATION_BOUNDARIES = Boundaries.logarithmic({ min: 0.01, max: 300, precision: 0.35 });

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.String.check(Schema.isPattern(/^[A-Za-z][\d+\-.A-Za-z]*$/v)).pipe(Schema.brand('Scheme'));

const ResumedState = Schema.Struct({ handle: Schema.String, issued: Schema.Boolean, state: Schema.OptionFromOptionalKey(Schema.String), aud: Schema.String });
const Leading = Schema.Struct({
    handle: Schema.optionalKey(Schema.String),
    dropped: Schema.optionalKey(Schema.Natural),
    notices: Schema.optionalKey(Notice.fields.event.pipe(Schema.Array)),
    early: Schema.optionalKey(Schema.Struct({ ...RunningEntry.fields, ended: Schema.optionalKey(Schema.Json) })),
    pending: Schema.optionalKey(RunningList),
});
const LEADING_PROPERTIES = Record.map(Leading.fields, (field) => Schema.toJsonSchemaDocument(field, { onExcessProperty: 'error' }).schema);
const isUuidV7 = Schema.is(Column.Uuid);
const isCalled = Schema.is(Schema.Struct({ _tag: Schema.tag('Request'), id: Schema.Union([Schema.String, Schema.Finite]), isNotification: Schema.optionalKey(Schema.Never) }));
const isCodedError = Schema.is(Schema.Struct({ code: McpSchema.McpErrorBase.fields.code }));
const isErrorResult = Schema.is(Schema.Struct({ isError: Schema.Literal(true) }));
const isInputRequired = Schema.is(McpSchema.InputRequired);
const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isJsonObject = Schema.is(Schema.JsonObject);
const isToolJson = Schema.is(McpSchema.ToolJson);
const decodeProgressToken = Schema.decodeUnknownOption(McpSchema.ProgressToken);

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
        readonly open: (options: {
            readonly scheme: string;
            readonly folder: string | undefined;
        }) => Effect.Effect<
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MIDDLEWARE]

const targets = {
    tools: (name: string) => ({ [ATTR_GEN_AI_TOOL_NAME]: name }),
    resources: (uri: string) => ({ [ATTR_MCP_RESOURCE_URI]: uri }),
    prompts: (name: string) => ({ [ATTR_GEN_AI_PROMPT_NAME]: name }),
};
const operations = {
    [MCP_METHOD_NAME_VALUE_TOOLS_CALL]: (target: string) => ({ [ATTR_MCP_METHOD_NAME]: MCP_METHOD_NAME_VALUE_TOOLS_CALL, ...targets.tools(target), [ATTR_GEN_AI_OPERATION_NAME]: GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL }),
    [MCP_METHOD_NAME_VALUE_RESOURCES_READ]: (target: string) => ({ [ATTR_MCP_METHOD_NAME]: MCP_METHOD_NAME_VALUE_RESOURCES_READ, ...targets.resources(target) }),
    [MCP_METHOD_NAME_VALUE_PROMPTS_GET]: (target: string) => ({ [ATTR_MCP_METHOD_NAME]: MCP_METHOD_NAME_VALUE_PROMPTS_GET, ...targets.prompts(target) }),
    [MCP_METHOD_NAME_VALUE_COMPLETION_COMPLETE]: (_target: string) => ({ [ATTR_MCP_METHOD_NAME]: MCP_METHOD_NAME_VALUE_COMPLETION_COMPLETE }),
} as const;
const McpMethod = Schema.Literals(Struct.keys(operations));
const isTrackedMethod = Schema.is(McpMethod);
const makeOperationMetrics = ({ maxTargets = DEFAULT_MAX_METRIC_TARGETS, boundaries = DEFAULT_DURATION_BOUNDARIES }: { readonly maxTargets?: number | undefined; readonly boundaries?: Boundaries | undefined } = {}) =>
    Operation.make({
        duration: { name: METRIC_MCP_SERVER_OPERATION_DURATION, description: 'MCP request or notification duration as observed on the receiver from the time it was received until the result or ack is sent.', boundaries },
        attributes: Schema.Struct({
            [ATTR_MCP_METHOD_NAME]: McpMethod,
            [ATTR_GEN_AI_OPERATION_NAME]: Schema.optionalKey(Schema.Literal(GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL)),
            [ATTR_GEN_AI_TOOL_NAME]: Schema.optionalKey(Instrument.capped(Schema.NonEmptyString, { max: maxTargets })),
            [ATTR_MCP_RESOURCE_URI]: Schema.optionalKey(Instrument.capped(Schema.NonEmptyString, { max: maxTargets })),
            [ATTR_GEN_AI_PROMPT_NAME]: Schema.optionalKey(Instrument.capped(Schema.NonEmptyString, { max: maxTargets })),
        }),
        exitAttributes: Exit.match({
            onSuccess: (value) => (isErrorResult(value) ? { [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER } : {}),
            onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: cause.pipe(Cause.findErrorOption, Option.filter(isCodedError), Option.match({ onNone: () => Operation.errorType(cause), onSome: ({ code }) => `${code}` })) }),
        }),
    });
const defaultOperationMetrics = makeOperationMetrics();
const handleMiddleware = McpServer.middleware<{ provides: Handle }>()((effect) => Effect.provideService(effect, Handle, handleState));
const rankCompletions =
    <C, R>(complete: (input: string, context: C) => Effect.Effect<McpSchema.CompleteResult, McpSchema.InternalError, R>) =>
    (input: string, context: C) =>
        Effect.map(complete(input, context), ({ completion: { values }, ...rest }) => {
            const ordered = Query.default.index(values, Array.of).rank(input);
            return McpSchema.CompleteResult.make({ ...rest, completion: { values: ordered, total: ordered.length } });
        });

// --- [STATE_TRANSITIONS]

const textBlock = (text: string) => McpSchema.TextContent.make({ text });
const errorResult = ({ message }: { readonly message: string }) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [textBlock(message)] }));
const applyRoute =
    ({ limit, sequence, routed }: { readonly limit: number; readonly sequence: number; readonly routed: Routed }) =>
    (slot: HandleState): HandleState =>
        Option.match(routed, {
            onNone: () => slot,
            onSome: ({ notice, state = slot.state }) => {
                const merged = notice === undefined ? slot.notices : Array.sortWith([...Array.filter(slot.notices, (each) => !Option.exists(each.key, (held) => held === notice.key)), Notice.make({ sequence, event: notice.event, key: Option.fromUndefinedOr(notice.key) })], (each: Notice) => each.sequence, Number.Order);
                const gone = Number.max(merged.length - limit, 0);
                return state === slot.state && merged === slot.notices ? slot : { ...slot, state, dropped: slot.dropped + gone, notices: Array.drop(merged, gone) };
            },
        });
const flushHeld = (slot: HandleState): HandleState => slot.held.reduce<HandleState>((next, step) => step(next), { ...slot, held: [] });
const removeRunning =
    (call: number) =>
    (slot: HandleState): HandleState => ({ ...slot, running: Array.filter(slot.running, (each) => each.call !== call) });
const recordCompletion =
    ({ limit, sequence, call, tool, exit }: Pick<RunningCall, 'call' | 'tool'> & { readonly limit: number; readonly sequence: number; readonly exit: CallExit }) =>
    (slot: HandleState): HandleState => {
        const { fields, blocks } = Exit.match(exit, {
            onSuccess: (outcome) =>
                Match.value(outcome).pipe(
                    Match.when(isInputRequired, () => ({ fields: { inputRequired: true }, blocks: [] })),
                    Match.orElse(({ content, isError, structuredContent }) => {
                        const [text, media] = Array.partition(content, (block) => (block.type === 'text' ? Result.succeed(block.text) : Result.fail(block)));
                        return { fields: { ...(isError === true && { isError: true }), ...(isJsonObject(structuredContent) ? { result: structuredContent } : Record.getSomes({ text: Option.liftPredicate(text, Array.isReadonlyArrayNonEmpty) })) }, blocks: media };
                    }),
                ),
            onFailure: (cause) => ({ fields: Cause.hasInterruptsOnly(cause) ? { interrupted: true } : { isError: true, text: Cause.prettyErrors(cause).map((error) => Formatter.format(error)) }, blocks: [] }),
        });
        return applyRoute({ limit, sequence, routed: Option.some({ notice: { event: { finished: { call, tool, ...fields } } } }) })({ ...removeRunning(call)(slot), blocks: [...slot.blocks, ...blocks] });
    };
const endCall = (state: ServerState, { row, callEnd }: { readonly row: TxSubscriptionRef.TxSubscriptionRef<HandleState>; readonly callEnd: TxRef.TxRef<CallEnd> }, change: Partial<CallEnd>) =>
    Effect.tx(
        Effect.gen(function* () {
            const before = yield* TxRef.get(callEnd);
            const after = { ...before, ...change };
            yield* TxRef.set(callEnd, after);
            yield* Match.value({ ...after, fresh: Option.isNone(before.exit) || Option.isNone(before.detached) }).pipe(
                Match.when(
                    { exit: Option.isSome, detached: Option.isSome, fresh: true },
                    ({
                        exit,
                        detached: {
                            value: { call, tool },
                        },
                    }) =>
                        Exit.isFailure(exit.value) && exit.value.cause.pipe(Cause.findErrorOption, Option.exists(Cause.isNoSuchElementError))
                            ? TxSubscriptionRef.update(row, removeRunning(call))
                            : Effect.flatMap(state.nextSequence, (sequence) => TxSubscriptionRef.update(row, recordCompletion({ limit: state.limit, sequence, call, tool, exit: exit.value }))),
                ),
                Match.when({ exit: Option.isNone, detached: Option.isSome }, ({ detached }) => TxSubscriptionRef.update(row, (slot) => (slot.running.includes(detached.value) ? slot : { ...slot, running: [...slot.running, detached.value] }))),
                Match.orElse(() => Effect.void),
            );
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
    maxMetricTargets,
    durationBoundaries,
}: {
    readonly implementation: McpSchema.Implementation & { readonly name: typeof Scheme.Type };
    readonly retention: Duration.Duration;
    readonly limit: number;
    readonly within: Duration.Duration;
    readonly state?: string;
    readonly draining?: Deferred.Deferred<void>;
    readonly maxMetricTargets?: number | undefined;
    readonly durationBoundaries?: Boundaries | undefined;
}) {
    const [server, scope, live, random, crypto, signal, persisted, visibilitySnapshot] = yield* Effect.all([
        McpServer.McpServer,
        Effect.scope,
        TxSubscriptionRef.make<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<HandleState>>>({}),
        SecureRandom.SecureRandom,
        Effect.context<Aead.Aead | SecureRandom.SecureRandom>(),
        UndefinedOr.match(draining, { onUndefined: () => Deferred.make<void>(), onDefined: Effect.succeed }),
        Ref.make(Record.empty<string, (held: Context.Context<never>) => Effect.Effect<Schema.Json>>()),
        Ref.make<Record.ReadonlyRecord<keyof typeof targets, Record.ReadonlyRecord<string, boolean>>>({ tools: {}, resources: {}, prompts: {} }),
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
    const operationMetrics = maxMetricTargets !== undefined || durationBoundaries !== undefined ? makeOperationMetrics({ maxTargets: maxMetricTargets, boundaries: durationBoundaries }) : defaultOperationMetrics;
    yield* Layer.build(McpServer.middleware((effect, { method, target }) => (isTrackedMethod(method) ? operationMetrics.measure(effect, operations[method](target)) : effect), { global: true }));
    const handleArgument = Schema.Struct({ handle: Schema.optionalKey(Schema.String.annotate({ description: `Handle from a prior result; omit to start one (resets after ${Duration.format(retention)} idle)` })) });
    const handleProperties = Record.map(handleArgument.fields, (field) => Schema.toJsonSchemaDocument(field).schema);
    return { implementation, limit, within, server, scope, live, handles, nextSequence, random, crypto, key, draining: signal, persisted, visibilitySnapshot, handleArgument, handleProperties };
});
const visibilityServices = (state: ServerState, { kind, key }: { readonly kind: keyof typeof targets; readonly key: string }, { annotations, services = Context.empty() }: Pick<Parameters<McpServer.McpServer['Service']['addResource']>[0], 'annotations' | 'services'>) =>
    annotations.pipe(
        Context.getOrUndefined(Visibility),
        UndefinedOr.match({
            onUndefined: () => Effect.succeed(services),
            onDefined: (visible) => {
                const checked = visible.pipe(
                    Effect.tapCause((cause) => Effect.annotateLogs(Effect.logError('visibility check failed', cause), targets[kind](key))),
                    orInternalError,
                );
                return checked.pipe(
                    Effect.flatMap((shown) => Ref.update(state.visibilitySnapshot, (held) => ({ ...held, [kind]: { ...held[kind], [key]: shown } }))),
                    Effect.ignore,
                    Effect.andThen(Layer.buildWithScope(McpServer.visibility(() => checked).layer, state.scope)),
                    Effect.map((middleware) => Context.merge(services, middleware)),
                );
            },
        }),
    );
const exposeTool = (state: ServerState) => (tool: McpSchema.Tool) =>
    McpSchema.Tool.make({
        ...tool,
        inputSchema: { ...tool.inputSchema, properties: { ...tool.inputSchema.properties, ...state.handleProperties } },
        ...(isToolJson(tool.outputSchema) && {
            outputSchema: {
                ...Struct.omit(tool.outputSchema, ['required']),
                properties: { ...LEADING_PROPERTIES, ...tool.outputSchema.properties },
                ...(Array.isReadonlyArrayNonEmpty(tool.outputSchema.required ?? []) && { anyOf: [{ required: tool.outputSchema.required }, { required: ['early'] satisfies (keyof typeof Leading.fields)[] }] }),
            },
        }),
    });
const admitTool = (state: ServerState) => (tool: McpSchema.Tool) => {
    const reserved = [...Array.intersection(Record.keys(state.handleProperties), Record.keys(tool.inputSchema.properties ?? {})), ...Array.intersection(Record.keys(LEADING_PROPERTIES), isToolJson(tool.outputSchema) ? Record.keys(tool.outputSchema.properties ?? {}) : [])];
    return Array.isReadonlyArrayNonEmpty(reserved) ? Effect.logError(`unregistered, server adds ${reserved.join(', ')} to every tool`).pipe(Effect.annotateLogs(targets.tools(tool.name)), Effect.as(false)) : Effect.succeed(true);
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
            onNone: () => Effect.flatMap(state.random.uuidV7(), (uuid) => RcMap.get(state.handles, uuid)),
            onSome: (known) =>
                state.handles.pipe(
                    RcMap.getOption(known),
                    Effect.flatMap(
                        Option.match({
                            onSome: Effect.succeed,
                            onNone: () =>
                                Effect.succeed(known).pipe(
                                    Effect.filterOrFail(isUuidV7, () => McpSchema.InvalidParams.make({ message: `handle ${known}: not issued here, omit handle for a new one` })),
                                    Effect.flatMap((issued) => RcMap.get(state.handles, issued)),
                                ),
                        }),
                    ),
                ),
        });
        const call = yield* Effect.acquireRelease(
            TxSubscriptionRef.modify(row, (slot): [number, HandleState] => [slot.calls + 1, { ...slot, calls: slot.calls + 1, inProgress: slot.inProgress + 1 }]),
            () => TxSubscriptionRef.update(row, (slot) => ({ ...(slot.inProgress > 1 ? slot : flushHeld(slot)), inProgress: slot.inProgress - 1 })),
        );
        const issued = call === 1 || Option.exists(resumed, Struct.get('issued')) ? Option.some(id) : Option.none();
        const [blocks, asked, pace, early, callEnd] = yield* Effect.all([
            Ref.make(Array.empty<McpSchema.ContentBlock>()),
            Deferred.make<McpSchema.InputRequired>(),
            SubscriptionRef.make({ last: -1, offset: 0 }),
            SubscriptionRef.make(Array.empty<Stream.Stream<Schema.Json>>()),
            TxRef.make<CallEnd>({ exit: Option.none(), detached: Option.none() }),
        ]);
        const token = decodeProgressToken(request.requestMetadata?.progressToken);
        const ends = SubscriptionRef.changes(early).pipe(Stream.switchMap((streams) => Stream.mergeAll(streams, { concurrency: 'unbounded' })));
        const notify = (report: Parameters<(typeof ToolCall)['Service']['progress']>[0]) =>
            token.pipe(
                Option.map((progressToken) => state.server.notifications['notifications/progress']({ progressToken, ...report })),
                Effect.transposeOption,
                Effect.asVoid,
            );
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
        const keepAlive = Option.match(token, {
            onNone: () => Effect.never,
            onSome: () =>
                pace.pipe(
                    SubscriptionRef.changes,
                    Stream.debounce(Duration.minutes(1)),
                    Stream.mapEffect(() => SubscriptionRef.updateAndGet(pace, Struct.evolve({ last: Number.increment, offset: Number.increment })).pipe(Effect.flatMap(({ last }) => notify({ progress: last })))),
                    Stream.runDrain,
                    Effect.andThen(Effect.never),
                ),
        });
        const returned = yield* Fiber.await(fiber).pipe(
            Effect.as(Option.none<Option.Option<Schema.Json>>()),
            Effect.raceFirst(Stream.runHead(ends).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.never, onSome: Effect.succeed })), Effect.timeoutOption(state.within), Effect.asSome)),
            Effect.raceFirst(keepAlive),
            Effect.interruptible,
        );
        yield* returned.pipe(Option.as(detach), Effect.transposeOption);
        const outcome = yield* Option.match(returned, {
            onNone: () => Fiber.join(fiber).pipe(Effect.tapError((error) => (Cause.isNoSuchElementError(error) ? wanted.pipe(Option.match({ onNone: () => RcMap.invalidate(state.handles, id), onSome: () => TxSubscriptionRef.update(row, (slot) => ({ ...slot, calls: Math.max(slot.calls - 1, 0) })) })) : Effect.void))),
            onSome: () => Effect.succeed(McpSchema.CallToolResult.make({ content: [], structuredContent: {} })),
        });
        return yield* Match.value(outcome).pipe(
            Match.when(isInputRequired, (required) =>
                Jwt.encrypt(ResumedState, { handle: id, issued: Option.isSome(issued), state: Option.fromUndefinedOr(required.requestState), aud: tool }, state.key).pipe(
                    Effect.provideContext(state.crypto),
                    Effect.orDie,
                    Effect.map((sealed): CallOutcome => McpSchema.InputRequired.make({ inputRequests: required.inputRequests, requestState: Redacted.value(sealed) })),
                ),
            ),
            Match.orElse((result) =>
                TxSubscriptionRef.modify(row, (held) => Function.pipe(flushHeld(held), (slot) => Tuple.make(Struct.pick(slot, ['dropped', 'notices', 'blocks', 'running']), { ...slot, dropped: 0, notices: [], blocks: [] }))).pipe(
                    Effect.map((taken): CallOutcome => {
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
                        return Option.match(Option.liftPredicate(result.structuredContent, isJsonObject), {
                            onNone: () =>
                                McpSchema.CallToolResult.make({
                                    ...result,
                                    content: Record.isEmptyReadonlyRecord(leading)
                                        ? [...result.content, ...taken.blocks]
                                        : Function.pipe(
                                              Array.partition(result.content, (block) => (result.isError === true && block.type === 'text' ? Result.fail(block.text) : Result.succeed(block))),
                                              ([kept, failure]) => [textBlock(Formatter.formatJson(Array.match(failure, { onEmpty: () => leading, onNonEmpty: (lines) => ({ failure: lines.join('\n'), ...leading }) }))), ...kept, ...taken.blocks],
                                          ),
                                }),
                            onSome: (structured) => {
                                const raw = Formatter.formatJson(structured);
                                const merged = Record.isEmptyReadonlyRecord(leading) ? structured : { ...leading, ...structured };
                                return McpSchema.CallToolResult.make({ ...result, structuredContent: merged, content: [textBlock(merged === structured ? raw : Formatter.formatJson(merged)), ...result.content.filter((block) => block.type !== 'text' || block.text !== raw), ...taken.blocks] });
                            },
                        });
                    }),
                ),
            ),
        );
    }).pipe(Effect.catchIf(isInvalidParams, errorResult), Effect.uninterruptible, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.fnUntraced(function* (settings: Parameters<typeof openServerState>[0]) {
    const state = yield* openServerState(settings);
    const service = {
        implementation: McpSchema.Implementation.make(state.implementation),
        uri: (path: string) => `${state.implementation.name}://${path}`,
        events: <A>({ stream, route }: { readonly stream: Stream.Stream<A>; readonly route: (event: A, state: Context.Context<never>) => Routed }) =>
            Stream.runForEach(stream, (event) =>
                Effect.tx(
                    Effect.gen(function* () {
                        const [at, rows] = yield* Effect.all([state.nextSequence, TxSubscriptionRef.get(state.live)]);
                        const step = (current: HandleState): HandleState => applyRoute({ limit: state.limit, sequence: at, routed: route(event, current.state) })(current);
                        yield* Effect.forEach(
                            Record.values(rows),
                            TxSubscriptionRef.update((slot: HandleState): HandleState => (slot.inProgress > 0 ? { ...slot, held: [...slot.held, step] } : step(slot))),
                            { discard: true },
                        );
                    }),
                ),
            ).pipe(Effect.forkScoped, Effect.asVoid),
        states: <A>(reference: Context.Reference<A>) =>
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
                            Effect.matchEffect({ onFailure: (error) => Effect.logWarning('stored handle state undecodable, default kept', Cause.fail(error)).pipe(Effect.annotateLogs({ key: stored }), Effect.as(Option.none<A>())), onSuccess: Effect.succeedSome }),
                        ),
                ),
            );
            yield* Effect.all(
                Record.collect(Record.intersection(rows, decoded, Tuple.make), (_, [row, value]) =>
                    TxSubscriptionRef.update(row, (slot): HandleState => ({ ...slot, pending: Record.remove(slot.pending, stored), state: Option.match(value, { onNone: () => slot.state, onSome: (parsed) => Context.add(slot.state, reference, parsed) }) })),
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
                tools: Effect.all(Record.fromIterableWith(state.server.tools, ({ tool, annotations }) => [tool.name, Context.get(annotations, Visibility)])),
                resources: Effect.all({
                    ...Record.fromIterableWith(state.server.resources, ({ resource, annotations }) => [resource.uri, Context.get(annotations, Visibility)]),
                    ...Record.fromIterableWith(state.server.resourceTemplates, ({ template, annotations }) => [template.uriTemplate, Context.get(annotations, Visibility)]),
                }),
                prompts: Effect.all(Record.fromIterableWith(state.server.prompts, ({ prompt, annotations }) => [prompt.name, Context.get(annotations, Visibility)])),
            });
            const before = yield* Ref.getAndSet(state.visibilitySnapshot, current);
            yield* Effect.forEach(
                Array.filter(Record.keys(current), (kind) => Record.some(Record.intersection(current[kind], before[kind], Boolean.xor), Function.identity)),
                (kind) => state.server.notifications[`notifications/${kind}/list_changed`]({}),
                { discard: true },
            );
        }),

        install: <E, R>(app: Layer.Layer<never, E, R>): Effect.Effect<void, E, Scope.Scope | Exclude<R, Server | McpServer.McpServer | McpServer.McpRequest.From<'Requires', Handle>>> =>
            Layer.build(app.pipe(Layer.provide([handleMiddleware.layer, Layer.succeedContext(Context.make(McpServer.McpServer, served).pipe(Context.add(Server, service)))]))).pipe(Effect.andThen(Effect.addFinalizer(() => service.drain))),
    } as const;
    const served = McpServer.McpServer.of({
        ...state.server,
        addTool: (options) =>
            visibilityServices(state, { kind: 'tools', key: options.tool.name }, options).pipe(
                Effect.flatMap((services) =>
                    state.server.addTool({ ...options, tool: exposeTool(state)(options.tool), handle: (payload: Record.ReadonlyRecord<string, unknown>) => runToolCall(state, { tool: options.tool.name, payload, invoke: (args) => Effect.catchTag(options.handle(args), 'InvalidParams', errorResult) }), services }),
                ),
                Effect.when(admitTool(state)(options.tool)),
                Effect.asVoid,
            ),
        addToolSource: (options) =>
            state.server.addToolSource({
                ...options,
                list: Effect.flatMap(options.list, (tools) => Effect.map(Effect.filter(tools, admitTool(state)), Array.map(exposeTool(state)))),
                call: (name, payload) => runToolCall(state, { tool: name, payload, invoke: (args) => Effect.catchTags(options.call(name, args), { InvalidParams: errorResult, InternalError: errorResult }) }),
            }),
        addResource: (options) => Effect.flatMap(visibilityServices(state, { kind: 'resources', key: options.resource.uri }, options), (services) => state.server.addResource({ ...options, services })),
        addResourceTemplate: (options) => Effect.flatMap(visibilityServices(state, { kind: 'resources', key: options.template.uriTemplate }, options), (services) => state.server.addResourceTemplate({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
        addPrompt: (options) => Effect.flatMap(visibilityServices(state, { kind: 'prompts', key: options.prompt.name }, options), (services) => state.server.addPrompt({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
    });
    return service;
});
const prepare = Effect.fnUntraced(function* <E, R>(
    manifest: { readonly name: typeof Scheme.Type } & Pick<Parameters<typeof McpServer.layerHttp>[0], 'version' | 'description' | 'websiteUrl' | 'icons' | 'extensions' | 'cacheHints'>,
    { instructions, ...settings }: Omit<Parameters<typeof make>[0], 'implementation'> & { readonly instructions: readonly string[] },
    app: Layer.Layer<never, E, R>,
) {
    const server = yield* McpServer.McpServer;
    const scoped = yield* Server.make({ implementation: Struct.pick(manifest, ['name', 'version', 'description', 'websiteUrl', 'icons']), ...settings });
    yield* scoped.install(app);
    const shown = yield* Effect.filter([...server.tools, ...server.resources, ...server.resourceTemplates, ...server.prompts], ({ annotations }) => Context.get(annotations, Visibility));
    return { ...manifest, protocols: Server.protocols, instructions: Array.dedupe([...instructions, ...Array.flatMap(shown, ({ annotations }) => Context.get(annotations, Instructions))]).join('\n') };
});
const routes = Function.flow(
    <E, R>(manifest: Parameters<typeof prepare>[0], { address, hosts, ...settings }: Parameters<typeof prepare>[1] & { readonly address: Host.HostPort; readonly hosts: readonly string[] }, app: Layer.Layer<never, E, R>) => {
        const names = ['localhost', ...Array.map(NetAddress.loopbackAddresses, NetAddress.formatUrlHost)];
        const bound = Host.formatHostPort(address);
        const allowedOrigins = Array.cartesianWith(['http', 'https'], [...hosts, ...Array.map([...hosts, ...names], (name) => `${name}:${address.port}`), bound], (scheme, host) => `${scheme}://${host}`);
        return prepare(manifest, settings, app).pipe(
            Effect.map((options) =>
                Layer.merge(
                    McpServer.layerHttp({ ...options, path: '/', allowSessionTermination: true, allowedOrigins }),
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
                ),
            ),
        );
    },
    Layer.unwrap,
    Layer.catchCause((cause) => {
        const message = Cause.pretty(cause);
        const serialization = RpcSerialization.jsonRpc({ strict: true });
        const unavailable = HttpServerResponse.text(message, { status: HttpStatus.fromLiteral('ServiceUnavailable') });
        const exit: RpcMessage.ResponseExitEncoded['exit'] = { _tag: 'Failure', cause: [{ _tag: 'Fail', error: McpSchema.InternalError.make({ message }) }] };
        const answered = Effect.gen(function* () {
            const request = yield* HttpServerRequest.HttpServerRequest;
            const parser = serialization.makeUnsafe();
            const body = yield* request.text;
            const messages = yield* Effect.try({ try: () => parser.decode(body), catch: (error) => McpSchema.ParseError.make({ message: `${request.method} ${request.url} holds no JSON-RPC message`, data: error }) });
            const encoded = parser.encode(messages.filter(isCalled).map(({ id }): RpcMessage.ResponseExitEncoded => ({ _tag: 'Exit', requestId: id, exit })));
            return encoded === undefined ? HttpServerResponse.empty({ status: HttpStatus.fromLiteral('Accepted') }) : HttpServerResponse.raw(encoded, { contentType: serialization.contentType });
        });
        return Layer.mergeAll(Layer.effectDiscard(Effect.logError('application failed to start', cause)), HttpRouter.add('POST', '/', answered), HttpRouter.add('GET', '/', unavailable), HttpRouter.add('DELETE', '/', unavailable));
    }),
);

// --- [SERVER] --------------------------------------------------------------------------

class Server extends Context.Service<Server>()('@rasm/mcp/server', { make }) {
    static readonly Handle = Handle;
    static readonly HandleStore = HandleStore;
    static readonly protocols = Option.getOrThrow(
        Option.liftPredicate(
            Array.sortWith(Record.values(McpProtocol), (adapter: McpProtocol.ProtocolAdapter) => adapter.protocolVersion, Order.flip(Order.String)),
            Array.isArrayNonEmpty,
        ),
    );
    static readonly scheme = Schema.decodeEffect(Scheme);
    static readonly Instructions = Instructions;
    static readonly Visibility = Visibility;
    static readonly orInternalError = orInternalError;
    static readonly prepare = prepare;
    static readonly routes = routes;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Server };
