import { ATTR_ERROR_TYPE, ATTR_GEN_AI_OPERATION_NAME, ATTR_GEN_AI_PROMPT_NAME, ATTR_GEN_AI_TOOL_NAME, ATTR_MCP_METHOD_NAME, ATTR_MCP_RESOURCE_URI, ERROR_TYPE_VALUE_OTHER, GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL, METRIC_MCP_SERVER_OPERATION_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Report, Row } from '@rasm/agent-report';
import { Column } from '@rasm/database/column';
import { Query } from '@rasm/search/query';
import { Array, Boolean, Cause, Context, Data, Deferred, Duration, Effect, Exit, Fiber, FiberSet, Function, Layer, Match, Metric, Number, Option, Order, Predicate, RcMap, Record, Redacted, Ref, Result, Schema, type Scope, Stream, Struct, SubscriptionRef, Tuple, TxRef, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpProtocol, McpSchema, McpServer, type Tool, type Toolkit } from 'effect/ai';
import { type Aead, SecureRandom } from 'effect/crypto';
import { HttpRouter, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HttpApiBuilder, HttpApiError } from 'effect/http-api';
import { Jwk, Jwt } from 'effect/jose';
import { Host, NetAddress } from 'effect/net';
import { HandlesApi } from '#/handles';
import { HandleStore } from '#/store';
import { registerToolkit, ToolCall } from '#/toolkit';

// --- [TYPES] ---------------------------------------------------------------------------

interface HandleState {
    readonly state: Context.Context<never>;
    readonly pending: Record.ReadonlyRecord<string, Schema.Json>;
    readonly dropped: number;
    readonly held: readonly ((slot: HandleState) => HandleState)[];
    readonly notices: readonly (typeof HandlesApi.Notice.Type)[];
    readonly handed: readonly (typeof HandlesApi.Notice.Type)[];
    readonly rows: typeof HandlesApi.Rows.Type;
    readonly blocks: readonly McpSchema.ContentBlock[];
    readonly calls: number;
    readonly polls: number;
    readonly inProgress: number;
    readonly running: readonly { readonly call: number; readonly tool: string; readonly fiber: Fiber.Fiber<McpSchema.CallToolResult | McpSchema.InputRequired, McpSchema.InternalError>; readonly ends: Stream.Stream<string> }[];
}
interface CallEnd {
    readonly exit: Option.Option<Exit.Exit<McpSchema.CallToolResult | McpSchema.InputRequired, McpSchema.InternalError>>;
    readonly detached: Option.Option<HandleState['running'][number]>;
}
type RowChange = Data.TaggedEnum<{ Shown: { readonly row: typeof HandlesApi.Row.Type }; Cleared: { readonly key: string } }>;
type Routed = Option.Option<{ readonly notice?: { readonly text: string; readonly push: boolean; readonly key?: string }; readonly row?: RowChange; readonly state?: Context.Context<never> }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRESH: HandleState = { state: Context.empty(), pending: {}, dropped: 0, held: [], notices: [], handed: [], rows: { revision: 0, items: [] }, blocks: [], calls: 0, polls: 0, inProgress: 0, running: [] };
const STORED = [...Struct.keys(HandleStore.Record.fields), 'pending'] as const;
const COPIED = Struct.keys(Struct.omit(HandleStore.Record.fields, ['state', 'running']));

// --- [MODELS] --------------------------------------------------------------------------

const Coded = Schema.Struct({ code: McpSchema.McpErrorBase.fields.code });
const Resumed = Schema.Struct({ handle: Schema.String, issued: Schema.Boolean, state: Schema.OptionFromOptionalKey(Schema.String), aud: Schema.String });
const RowChange = Data.taggedEnum<RowChange>();
const isUuidV7 = Schema.is(Column.Uuid);
const sameRows = Schema.toEquivalence(HandlesApi.Rows.fields.items);

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentHandle = Context.Reference<Option.Option<TxSubscriptionRef.TxSubscriptionRef<HandleState>>>('@rasm/mcp/server/CurrentHandle', { defaultValue: Option.none });
const callRow = CurrentHandle.pipe(Effect.flatMap(Effect.fromOption), Effect.orDie);
const callState = {
    get: <A>(key: Context.Reference<A>) => Effect.map(Effect.flatMap(callRow, TxSubscriptionRef.get), ({ state }) => Context.get(state, key)),
    update: <A>(key: Context.Reference<A>, change: (current: A) => A) => Effect.flatMap(callRow, (slot) => TxSubscriptionRef.update(slot, (before) => ({ ...before, state: Context.add(before.state, key, change(Context.get(before.state, key))) }))),
    set: <A>(key: Context.Reference<A>, value: A) => callState.update(key, () => value),
    modify: <A, B>(key: Context.Reference<A>, change: (current: A) => readonly [B, A]) =>
        Effect.flatMap(callRow, (slot) =>
            TxSubscriptionRef.modify(slot, (before): [B, HandleState] => {
                const [result, next] = change(Context.get(before.state, key));
                return [result, { ...before, state: Context.add(before.state, key, next) }];
            }),
        ),
};
class Handle extends Context.Service<Handle, typeof callState>()('@rasm/mcp/server/Handle') {
    static readonly current = Effect.map(
        CurrentHandle,
        Option.map(() => callState),
    );
}

class Handles extends Context.Service<
    Handles,
    {
        readonly uri: (path: string) => string;
        readonly events: <A>(source: { readonly stream: Stream.Stream<A>; readonly route: (event: A, state: Context.Context<never>) => Routed; readonly press?: (key: string) => Effect.Effect<void, Error> }) => Effect.Effect<void, never, Scope.Scope>;
        readonly states: <A>(key: Context.Reference<A>) => Stream.Stream<readonly A[]>;
        readonly persist: <A, RD, RE>(key: string, reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) => Effect.Effect<void, never, RD | RE>;
        readonly drain: Effect.Effect<void>;
        readonly notifyListChanged: Effect.Effect<void, Error>;
        readonly bind: Effect.Effect<typeof HandlesApi.Binding.Type>;
        readonly poll: (handle: string, query: { readonly after: number; readonly rows: number; readonly idle: boolean; readonly wait: number }) => Effect.Effect<typeof HandlesApi.PollResult.Type, Cause.NoSuchElementError>;
        readonly press: (handle: string, key: string) => Effect.Effect<void, Cause.NoSuchElementError | Cause.UnknownError>;
        readonly release: (handle: string) => Effect.Effect<void, Cause.NoSuchElementError>;
    }
>()('@rasm/mcp/server/Handles') {
    static readonly protocols = Option.getOrThrow(Option.liftPredicate(Array.sort(Object.values(McpProtocol), Order.flip(Order.mapInput(Order.String, (adapter: McpProtocol.ProtocolAdapter) => adapter.protocolVersion))), Array.isArrayNonEmpty));
    static readonly scheme = Schema.decodeEffect(Schema.String.check(Schema.isPattern(/^[A-Za-z][\d+.A-Za-z-]*$/u)).pipe(Schema.brand('Scheme')));
    static readonly Instructions = Context.Reference<readonly string[]>('@rasm/mcp/server/Instructions', { defaultValue: () => [] });
    static readonly Visibility = Context.Reference<Effect.Effect<boolean, Error>>('@rasm/mcp/server/Visibility', { defaultValue: () => Effect.succeed(true) });
    static readonly RowChange = RowChange;
    static readonly orInternalError = Effect.mapError(({ message }: Error) => McpSchema.InternalError.make({ message }));
    static readonly persist = <A, RD, RE>(key: string, reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) => Handles.use((served) => served.persist(key, reference, schema));
    static readonly progress =
        <A>(report: (value: A, index: number) => Parameters<(typeof ToolCall)['Service']['progress']>[0]) =>
        <E, R>(self: Stream.Stream<A, E, R>) =>
            Stream.mapEffect(self, (value, index) => ToolCall.use(({ progress }) => Effect.as(progress(report(value, index)), value)));
    static readonly toolkit = <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown> }>>(toolkit: Toolkit.Toolkit<Tools>, options?: Parameters<typeof registerToolkit<Tools>>[1]) =>
        Layer.provide(Layer.effectDiscard(Effect.andThen(Handles, registerToolkit(toolkit, options))), handled.layer);
    static readonly layer = Effect.fnUntraced(function* ({
        scheme,
        retention,
        limit,
        budget,
        within,
        state: folder,
        draining: signal,
    }: {
        readonly scheme: Effect.Success<ReturnType<typeof Handles.scheme>>;
        readonly retention: Duration.Duration;
        readonly limit: number;
        readonly budget: number;
        readonly within: Duration.Duration;
        readonly state?: string;
        readonly draining?: Deferred.Deferred<void>;
    }) {
        const [server, scope, live, random, crypto, draining, persisted, pressers] = yield* Effect.all([
            McpServer.McpServer,
            Effect.scope,
            TxSubscriptionRef.make<Record.ReadonlyRecord<string, TxSubscriptionRef.TxSubscriptionRef<HandleState>>>({}),
            SecureRandom.SecureRandom,
            Effect.context<Aead.Aead | SecureRandom.SecureRandom>(),
            UndefinedOr.match(signal, { onUndefined: () => Deferred.make<void>(), onDefined: Effect.succeed }),
            Ref.make(Record.empty<string, (state: Context.Context<never>) => Effect.Effect<Schema.Json>>()),
            Ref.make(Array.empty<(key: string) => Effect.Effect<void, Error>>()),
        ]);
        const handles = yield* RcMap.make({
            lookup: (id: string) => Effect.tap(Effect.all({ id: Effect.succeed(id), row: TxSubscriptionRef.make(FRESH), fibers: FiberSet.make() }), ({ row }) => Effect.acquireRelease(TxSubscriptionRef.update(live, Record.set(id, row)), () => TxSubscriptionRef.update(live, Record.remove(id)))),
            idleTimeToLive: retention,
        });
        const store = yield* HandleStore.open({ scheme, folder });
        const sequence = yield* TxRef.make(store.sequence);
        const interrupted = yield* Effect.forEach(
            store.entries,
            Effect.fnUntraced(function* ({ handle, body }: (typeof store.entries)[number]) {
                const { row } = yield* RcMap.get(handles, handle);
                yield* TxSubscriptionRef.update(row, (slot) => ({ ...slot, ...Struct.pick(body, COPIED), pending: body.state }));
                return Array.map(body.running, (each) => ({ ...each, row }));
            }, Effect.scoped),
        );
        yield* store.sync({
            live,
            sequence,
            unchanged: unchangedHandle,
            encode: (slot) =>
                Effect.flatMap(Ref.get(persisted), (registry) =>
                    Effect.map(Effect.all(Record.map(registry, Function.apply(slot.state))), (state) => ({
                        ...Struct.pick(slot, COPIED),
                        state: { ...slot.pending, ...state },
                        running: Array.map(slot.running, Struct.pick(['call', 'tool'])),
                    })),
                ),
        });
        const numbered = TxRef.modify(sequence, (count) => [count + 1, count + 1]);
        yield* Effect.forEach(Array.flatten(interrupted), ({ row, ...call }) => Effect.tx(Effect.flatMap(numbered, (at) => TxSubscriptionRef.update(row, finish(limit, at, call, Exit.interrupt())))), { discard: true });
        const key = yield* Effect.orDie(Jwk.importSecret(store.secret, 'dir'));
        const kept = Duration.format(retention);
        const HandleArgument = Schema.Struct({ handle: Schema.optionalKey(Schema.String.annotate({ description: `Handle a result gave, omit to start one; a handle idle for ${kept} ends` })) });
        const findHandle = (known: string) => Effect.flatMap(RcMap.getOption(handles, known), Effect.fromOption);
        const issueHandle = Effect.flatMap(random.uuidV7(), (id) => RcMap.get(handles, id));
        const added = Record.map(HandleArgument.fields, (field) => Schema.toJsonSchemaDocument(field).schema);
        const open = (tool: string, sealed: string) =>
            Effect.provideContext(Effect.mapBoth(Jwt.decrypt(Resumed, sealed, key, { audience: tool }), { onFailure: () => McpSchema.InvalidParams.make({ message: 'requestState: not issued for this tool here, call again without it' }), onSuccess: ({ claims }) => claims }), crypto);
        const gate = (subject: Readonly<Record<string, string>>, { annotations, services = Context.empty() }: Pick<Parameters<McpServer.McpServer['Service']['addResource']>[0], 'annotations' | 'services'>) =>
            Effect.map(Layer.buildWithScope(McpServer.visibility(() => Handles.orInternalError(Effect.tapCause(Context.get(annotations, Handles.Visibility), (cause) => Effect.annotateLogs(Effect.logError('visibility check failed', cause), subject)))).layer, scope), (gated) => Context.merge(services, gated));
        const listed = yield* Ref.make<Record.ReadonlyRecord<'tools' | 'resources' | 'prompts', Record.ReadonlyRecord<string, boolean>>>({ tools: {}, resources: {}, prompts: {} });
        const notifyListChanged = Effect.gen(function* () {
            const current = yield* Effect.all({
                tools: Effect.all(Record.fromIterableWith(server.tools, ({ tool, annotations }) => [tool.name, Context.get(annotations, Handles.Visibility)])),
                resources: Effect.all({
                    ...Record.fromIterableWith(server.resources, ({ resource, annotations }) => [resource.uri, Context.get(annotations, Handles.Visibility)]),
                    ...Record.fromIterableWith(server.resourceTemplates, ({ template, annotations }) => [template.uriTemplate, Context.get(annotations, Handles.Visibility)]),
                }),
                prompts: Effect.all(Record.fromIterableWith(server.prompts, ({ prompt, annotations }) => [prompt.name, Context.get(annotations, Handles.Visibility)])),
            });
            const before = yield* Ref.getAndSet(listed, current);
            yield* Effect.forEach(Record.keys(current), (kind) => (Record.some(Record.intersection(current[kind], before[kind], Boolean.xor), Function.identity) ? server.notifications[`notifications/${kind}/list_changed`]({}) : Effect.void), { discard: true });
        });
        yield* Layer.build(metrics.layerGlobal);
        const gatedServer = McpServer.McpServer.of({
            ...server,
            addTool: (options) => {
                const tool = McpSchema.Tool.make({ ...Struct.omit(options.tool, ['outputSchema']), inputSchema: { ...options.tool.inputSchema, properties: { ...options.tool.inputSchema.properties, ...added } } });
                const handle = Effect.fnUntraced(
                    function* (payload: Record.ReadonlyRecord<string, Schema.Json>) {
                        const [{ handle: given }, request] = yield* Effect.all([Effect.mapError(Schema.decodeEffect(HandleArgument)(payload), ({ issue }) => ToolCall.invalidParams(issue)), McpSchema.McpRequestContext]);
                        const resumed = yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(request.requestState), (sealed) => open(options.tool.name, sealed)));
                        const wanted = Option.firstSomeOf([Option.map(resumed, Struct.get('handle')), Option.fromUndefinedOr(given)]);
                        const { id, row, fibers } = yield* Option.match(wanted, {
                            onNone: () => issueHandle,
                            onSome: (known) => Effect.mapError(findHandle(known), () => McpSchema.InvalidParams.make({ message: `handle ${known}: ${isUuidV7(known) ? `expired after ${kept} idle` : 'not issued here'}, omit handle for a new one` })),
                        });
                        const issued = Option.isNone(wanted) || Option.exists(resumed, Struct.get('issued')) ? Option.some(new Row({ head: ['handle'], value: id, facts: ['pass on later calls'] })) : Option.none<Row>();
                        const left = TxSubscriptionRef.update(row, (slot) => ({ ...applyHeld(slot), inProgress: slot.inProgress - 1 }));
                        const call = yield* Effect.acquireRelease(
                            TxSubscriptionRef.modify(row, (slot): [number, HandleState] => [slot.calls + 1, { ...slot, calls: slot.calls + 1, inProgress: slot.inProgress + 1 }]),
                            () => left,
                        );
                        const [blocks, asked, pace, early, settled] = yield* Effect.all([
                            Ref.make(Array.empty<McpSchema.ContentBlock>()),
                            Deferred.make<McpSchema.InputRequired>(),
                            SubscriptionRef.make({ last: -1, offset: 0 }),
                            SubscriptionRef.make(Array.empty<Stream.Stream<string>>()),
                            TxRef.make({ exit: Option.none<Exit.Exit<McpSchema.CallToolResult | McpSchema.InputRequired, McpSchema.InternalError>>(), detached: Option.none<HandleState['running'][number]>() }),
                        ]);
                        const token = Schema.decodeUnknownOption(McpSchema.ProgressToken)(request.requestMetadata?.progressToken);
                        const ends = SubscriptionRef.changes(early).pipe(Stream.switchMap((streams) => Stream.mergeAll(streams, { concurrency: 'unbounded' })));
                        const notify = (report: Parameters<(typeof ToolCall)['Service']['progress']>[0]) => Option.match(token, { onNone: () => Effect.void, onSome: (progressToken) => server.notifications['notifications/progress']({ progressToken, ...report }) });
                        const poll = SubscriptionRef.updateAndGet(pace, Struct.evolve({ last: Number.increment, offset: Number.increment })).pipe(Effect.flatMap(({ last }) => notify({ progress: last })));
                        const ended = Stream.runHead(
                            Stream.mergeAll(
                                [
                                    Stream.map(ends, Option.some),
                                    Effect.sleep(within).pipe(Effect.as(Option.none<string>()), Stream.fromEffect),
                                    Option.match(token, { onNone: () => Stream.empty, onSome: () => pace.pipe(SubscriptionRef.changes, Stream.debounce(Duration.minutes(1)), Stream.mapEffect(Function.constant(poll)), Stream.drain) }),
                                ],
                                { concurrency: 'unbounded' },
                            ),
                        );
                        const answer = Effect.zipWith(Effect.catchTag(options.handle(Record.remove(payload, 'handle')), 'InvalidParams', refused), Ref.get(blocks), (outcome, more) =>
                            Schema.is(McpSchema.InputRequired)(outcome) ? outcome : McpSchema.CallToolResult.make({ ...Struct.omit(outcome, ['structuredContent']), content: [...textual(outcome), ...more] }),
                        ).pipe(
                            Effect.raceFirst(Deferred.await(asked)),
                            Effect.provideService(ToolCall, {
                                add: (block) => Ref.update(blocks, Array.append(block)),
                                progress: (report) => SubscriptionRef.modify(pace, ({ offset }) => [Struct.evolve(report, { progress: Number.sum(offset), total: UndefinedOr.map(Number.sum(offset)) }), { last: report.progress + offset, offset }]).pipe(Effect.flatMap(notify)),
                                input: (required) => Effect.andThen(Deferred.succeed(asked, required), Effect.never),
                                returnEarly: (stream) => SubscriptionRef.update(early, Array.append(stream)),
                                awaitRunning: Effect.map(TxSubscriptionRef.get(row), Struct.get('running')).pipe(Effect.flatMap(Effect.forEach((each) => (each.call < call ? Effect.raceFirst(Fiber.await(each.fiber), Stream.runHead(each.ends)) : Effect.void), { concurrency: 'unbounded', discard: true }))),
                                call,
                            }),
                            Effect.provideService(CurrentHandle, Option.some(row)),
                            Effect.updateService(McpSchema.McpRequestContext, (context) => ({ ...context, requestState: Option.getOrUndefined(Option.flatMap(resumed, Struct.get('state'))) })),
                            Effect.scoped,
                        );
                        const fiber = yield* answer.pipe(
                            Effect.onExit((exit) => endCall(row, limit, numbered, settled, { exit: Option.some(exit) })),
                            FiberSet.run(fibers),
                        );
                        const started = { call, tool: options.tool.name, fiber, ends };
                        const detach = endCall(row, limit, numbered, settled, { detached: Option.some(started) });
                        yield* Effect.addFinalizer((exit) => (Exit.hasInterrupts(exit) ? Effect.andThen(detach, fiber.pipe(Fiber.interrupt, Effect.when(Deferred.isDone(draining)), Effect.asVoid)) : Effect.void));
                        const returned = yield* Fiber.await(fiber).pipe(Effect.as(Option.none<Option.Option<string>>()), Effect.raceFirst(Effect.filterOrElse(ended, Option.isSome, () => Effect.never)), Effect.interruptible);
                        yield* Effect.when(detach, Effect.succeed(Option.isSome(returned)));
                        const outcome = yield* Option.match(returned, {
                            onNone: () => Fiber.join(fiber),
                            onSome: (text) => Effect.succeed(McpSchema.CallToolResult.make({ content: Option.toArray(text).map((line) => McpSchema.TextContent.make({ text: line })) })),
                        });
                        return yield* Schema.is(McpSchema.InputRequired)(outcome)
                            ? Jwt.encrypt(Resumed, { handle: id, issued: Option.isSome(issued), state: Option.fromUndefinedOr(outcome.requestState), aud: options.tool.name }, key).pipe(
                                  Effect.provideContext(crypto),
                                  Effect.orDie,
                                  Effect.map((sealed) => McpSchema.InputRequired.make({ inputRequests: outcome.inputRequests, requestState: Redacted.value(sealed) })),
                              )
                            : composeResult(outcome, { row, budget, issued, started });
                    },
                    Effect.catchTag('InvalidParams', refused),
                    Effect.uninterruptible,
                    Effect.scoped,
                );
                const reserved = Record.keys(added).filter((field) => Record.has(options.tool.inputSchema.properties ?? {}, field));
                return Array.match(reserved, {
                    onEmpty: () => Effect.flatMap(gate({ [ATTR_GEN_AI_TOOL_NAME]: options.tool.name }, options), (services) => server.addTool({ ...options, tool, handle, services })),
                    onNonEmpty: (taken) => Effect.annotateLogs(Effect.logError(`unregistered, server adds ${taken.join(', ')} to every tool`), { [ATTR_GEN_AI_TOOL_NAME]: options.tool.name }),
                });
            },
            addResource: (options) => Effect.flatMap(gate({ [ATTR_MCP_RESOURCE_URI]: options.resource.uri }, options), (services) => server.addResource({ ...options, services })),
            addResourceTemplate: (options) => Effect.flatMap(gate({ [ATTR_MCP_RESOURCE_URI]: options.template.uriTemplate }, options), (services) => server.addResourceTemplate({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
            addPrompt: (options) => Effect.flatMap(gate({ [ATTR_GEN_AI_PROMPT_NAME]: options.prompt.name }, options), (services) => server.addPrompt({ ...options, services, completions: Record.map(options.completions, rankCompletions) })),
        });
        const service = Handles.of({
            uri: (path) => `${scheme}://${path}`,
            events: ({ stream, route, press }) =>
                Ref.update(pressers, Array.appendAll(Array.fromNullishOr(press))).pipe(
                    Effect.andThen(
                        Stream.runForEach(stream, (event) =>
                            Effect.tx(
                                Effect.flatMap(Effect.all([numbered, TxSubscriptionRef.get(live)]), ([at, rows]) => {
                                    const routed = (slot: HandleState) => place(limit, at, route(event, slot.state), false)(slot);
                                    const raised = (slot: HandleState): HandleState => (slot.inProgress > 0 ? { ...slot, held: [...slot.held, routed] } : routed(slot));
                                    return Effect.forEach(Record.values(rows), TxSubscriptionRef.update(raised), { discard: true });
                                }),
                            ),
                        ),
                    ),
                    Effect.forkScoped,
                    Effect.asVoid,
                ),
            states: (reference) =>
                TxSubscriptionRef.changesStream(live).pipe(
                    Stream.switchMap((rows) => Array.match(Record.values(rows), { onEmpty: () => Stream.make(Array.empty<HandleState>()), onNonEmpty: (each) => Stream.zipLatestAll(...Array.map(each, TxSubscriptionRef.changesStream)) })),
                    Stream.map(Array.map((slot) => Context.get(slot.state, reference))),
                ),
            persist: Effect.fnUntraced(function* <A, RD, RE>(stored: string, reference: Context.Reference<A>, schema: Schema.Codec<A, unknown, RD, RE>) {
                const codec = Schema.toCodecJson(schema);
                const [context, rows] = yield* Effect.all([Effect.context<RD | RE>(), TxSubscriptionRef.get(live)]);
                yield* Ref.update(
                    persisted,
                    Record.set(stored, (held: Context.Context<never>) => held.pipe(Context.get(reference), Schema.encodeEffect(codec), Effect.provideContext(context), Effect.orDie)),
                );
                const values = yield* Effect.all(
                    Function.pipe(
                        yield* Effect.all(Record.map(rows, TxSubscriptionRef.get)),
                        Record.filterMap((slot) => Result.fromOption(Record.get(slot.pending, stored), Function.constVoid)),
                        Record.map((json) =>
                            Effect.matchEffect(Effect.provideContext(Schema.decodeEffect(codec)(json), context), {
                                onFailure: (error) => Effect.as(Effect.annotateLogs(Effect.logWarning('stored handle state undecodable, default kept', error), { key: stored }), Option.none<A>()),
                                onSuccess: Effect.succeedSome,
                            }),
                        ),
                    ),
                );
                yield* Effect.all(
                    Record.collect(Record.intersection(rows, values, Tuple.make), (_, [row, value]) =>
                        TxSubscriptionRef.update(
                            row,
                            Struct.evolve({
                                pending: (held: HandleState['pending']) => Record.remove(held, stored),
                                state: (held: Context.Context<never>) => Option.match(value, { onNone: () => held, onSome: (decoded) => Context.add(held, reference, decoded) }),
                            }),
                        ),
                    ),
                    { discard: true },
                );
            }),
            drain: Effect.gen(function* () {
                yield* Deferred.succeed(draining, undefined);
                const slots = yield* Effect.all(Record.map(yield* TxSubscriptionRef.get(live), TxSubscriptionRef.get));
                yield* Fiber.interruptAll(Record.values(slots).flatMap(({ running }) => running.map(Struct.get('fiber'))));
            }),
            notifyListChanged,
            bind: Effect.scoped(Effect.map(issueHandle, ({ id }) => ({ handle: id }))),
            poll: Effect.fnUntraced(function* (handle: string, { after, wait, ...query }: Parameters<Handles['Service']['poll']>[1]) {
                const { id, row } = yield* findHandle(handle);
                const turn = yield* TxSubscriptionRef.modify(row, (slot) => [slot.polls + 1, claim(after)(slot)]);
                const taken = Effect.tx(
                    Effect.gen(function* () {
                        const [known, slot] = yield* Effect.all([TxSubscriptionRef.get(live), TxSubscriptionRef.get(row)]);
                        yield* Effect.when(new Cause.NoSuchElementError(), Effect.succeed(!Record.has(known, id)));
                        const [answer, next] = yield* Option.match(hand(turn, query)(slot), { onNone: () => Effect.txRetry, onSome: Effect.succeed });
                        yield* TxSubscriptionRef.set(row, next);
                        return answer;
                    }),
                );
                const answered = yield* taken.pipe(Effect.timeoutOption(Duration.seconds(wait)), Effect.raceFirst(Effect.as(Deferred.await(draining), Option.none())));
                return yield* Option.match(answered, { onNone: () => Effect.map(TxSubscriptionRef.get(row), (slot) => ({ notices: [], rows: slot.rows })), onSome: Effect.succeed });
            }, Effect.scoped),
            press: Effect.fnUntraced(function* (handle: string, pressed: string) {
                const { row } = yield* findHandle(handle);
                const [slot, sources] = yield* Effect.all([TxSubscriptionRef.get(row), Ref.get(pressers)]);
                yield* Effect.when(new Cause.NoSuchElementError(), Effect.succeed(!slot.rows.items.some((item) => item.key === pressed)));
                yield* Effect.mapError(Effect.flip(Effect.forEach(sources, (run) => Effect.flip(run(pressed)))), (misses) => new Cause.UnknownError(misses, `row ${pressed}: press unanswered`));
            }, Effect.scoped),
            release: (handle) => Effect.scoped(findHandle(handle)).pipe(Effect.andThen(TxSubscriptionRef.update(live, Record.remove(handle))), Effect.andThen(RcMap.invalidate(handles, handle))),
        });
        return Context.make(McpServer.McpServer, gatedServer).pipe(Context.add(Handles, service));
    }, Layer.effectContext);
    static readonly layerStdio = <E, R>(manifest: Parameters<typeof serverOptions>[0], settings: Parameters<typeof serverOptions>[1], app: Layer.Layer<never, E, R>) =>
        Layer.unwrap(Effect.map(serverOptions(manifest, settings, app), ({ options }) => McpServer.layerStdio(options))).pipe(Layer.provideMerge(McpServer.McpServer.layer));
    static readonly layerHttp = <E, R>(manifest: Parameters<typeof serverOptions>[0], { address, hosts, ...settings }: Parameters<typeof serverOptions>[1] & { readonly address: Host.HostPort; readonly hosts: readonly string[] }, app: Layer.Layer<never, E, R>) => {
        const [names, bound] = [['localhost', ...Array.map(NetAddress.loopbackAddresses, NetAddress.formatUrlHost)], Host.formatHostPort(address)];
        const allowed = new Set([...hosts, ...names, bound]);
        const hostValidation = HttpRouter.middleware((next) => HttpServerRequest.HttpServerRequest.use((request) => (Option.exists(HttpServerRequest.toURL(request), ({ host, hostname }) => allowed.has(host) || allowed.has(hostname)) ? next : Effect.succeed(HttpServerResponse.empty({ status: 403 })))), {
            global: true,
        });
        const allowedOrigins = Array.cartesianWith(['http', 'https'], [...hosts, ...Array.map([...hosts, ...names], (name) => `${name}:${address.port}`), bound], (scheme, host) => `${scheme}://${host}`);
        const transport = Layer.unwrap(
            Effect.map(serverOptions(manifest, settings, app), ({ options, served }) =>
                Layer.merge(
                    McpServer.layerHttp({ ...options, path: '/', allowSessionTermination: true, allowedOrigins }),
                    HttpApiBuilder.layer(HandlesApi).pipe(
                        Layer.provide(
                            HttpApiBuilder.group(HandlesApi, 'handles', (handlers) =>
                                handlers.handleAll({
                                    bind: () => served.bind,
                                    poll: ({ params, query }) => Effect.mapError(served.poll(params.handle, query), () => HttpApiError.NotFound.make()),
                                    press: ({ params }) =>
                                        served.press(params.handle, params.key).pipe(
                                            Effect.tapErrorTag('UnknownError', (error) => Effect.logWarning(error)),
                                            Effect.mapError((error) => (Cause.isUnknownError(error) ? HttpApiError.ServiceUnavailable.make() : HttpApiError.NotFound.make())),
                                        ),
                                    release: ({ params }) => Effect.mapError(served.release(params.handle), () => HttpApiError.NotFound.make()),
                                }),
                            ),
                        ),
                    ),
                ),
            ),
        );
        return Layer.merge(transport.pipe(Layer.provideMerge(McpServer.McpServer.layer)), hostValidation);
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const serverOptions = Effect.fnUntraced(function* <E, R>(
    manifest: { readonly name: Parameters<typeof Handles.layer>[0]['scheme'] } & Pick<Parameters<typeof McpServer.layerHttp>[0], 'version' | 'description' | 'websiteUrl' | 'icons' | 'extensions' | 'cacheHints'>,
    { instructions, ...settings }: Omit<Parameters<typeof Handles.layer>[0], 'scheme'> & { readonly instructions: readonly string[] },
    app: Layer.Layer<never, E, R>,
) {
    const server = yield* McpServer.McpServer;
    const built = yield* Layer.build(Layer.provideMerge(app, Handles.layer({ scheme: manifest.name, ...settings })));
    const served = Context.get(built, Handles);
    yield* Effect.addFinalizer(() => served.drain);
    const shown = yield* Effect.filter([...server.tools, ...server.resources, ...server.resourceTemplates, ...server.prompts], ({ annotations }) => Context.get(annotations, Handles.Visibility));
    return { options: { ...manifest, protocols: Handles.protocols, instructions: Array.dedupe([...instructions, ...Array.flatMap(shown, ({ annotations }) => Context.get(annotations, Handles.Instructions))]).join('\n') }, served };
});
const operationDuration = Metric.mapInput(
    Metric.histogram(METRIC_MCP_SERVER_OPERATION_DURATION, {
        description: 'Seconds',
        boundaries: [0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 30, 60, 120, 300],
    }),
    Duration.toSeconds,
);
const failureAttributes = Match.type<Exit.Exit<unknown, unknown>>().pipe(
    Match.when({ _tag: 'Success', value: Schema.is(Schema.Struct({ isError: Schema.Literal(true) })) }, () => ({ [ATTR_ERROR_TYPE]: 'tool_error' })),
    Match.when({ _tag: 'Failure', cause: Cause.hasInterruptsOnly }, () => ({ [ATTR_ERROR_TYPE]: 'cancelled' })),
    Match.when({ _tag: 'Failure' }, ({ cause }) => Option.match(Option.filter(Cause.findErrorOption(cause), Schema.is(Coded)), { onNone: () => ({ [ATTR_ERROR_TYPE]: ERROR_TYPE_VALUE_OTHER }), onSome: ({ code }) => ({ [ATTR_ERROR_TYPE]: `${code}` }) })),
    Match.orElse(() => ({})),
);
const operations: Readonly<Partial<Record<McpServer.MiddlewareMethod, (target: string) => Readonly<Record<string, string>>>>> = {
    'tools/call': (target) => ({ [ATTR_GEN_AI_TOOL_NAME]: target, [ATTR_GEN_AI_OPERATION_NAME]: GEN_AI_OPERATION_NAME_VALUE_EXECUTE_TOOL }),
    'resources/read': (target) => ({ [ATTR_MCP_RESOURCE_URI]: target }),
    'prompts/get': (target) => ({ [ATTR_GEN_AI_PROMPT_NAME]: target }),
    'completion/complete': () => ({}),
};
const handled = McpServer.middleware<{ provides: Handle }>()((effect) => Effect.provideService(effect, Handle, callState));
const metrics = McpServer.middleware((effect, { method, target }) =>
    UndefinedOr.match(operations[method], {
        onUndefined: () => effect,
        onDefined: Effect.fnUntraced(function* (attributing) {
            const [duration, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
            yield* Metric.update(Metric.withAttributes(operationDuration, { [ATTR_MCP_METHOD_NAME]: method, ...attributing(target), ...failureAttributes(exit) }), duration);
            return yield* exit;
        }),
    }),
);
const rankCompletions =
    <C, R>(complete: (input: string, context: C) => Effect.Effect<McpSchema.CompleteResult, McpSchema.InternalError, R>) =>
    (input: string, context: C) =>
        Effect.map(complete(input, context), ({ completion: { values }, ...rest }) => {
            const ordered = Query.rank(input, values, Array.of);
            return McpSchema.CompleteResult.make({ ...rest, completion: { values: ordered, total: ordered.length } });
        });
const textual = ({ content, structuredContent }: McpSchema.CallToolResult) =>
    UndefinedOr.match(structuredContent, {
        onUndefined: () => content,
        onDefined: (stated) => {
            const shown = Predicate.isString(stated) ? stated : Report.text(Report.of(stated));
            return [...content.filter((block) => !(block.type === 'text' && (block.text === shown || block.text === JSON.stringify(stated)))), McpSchema.TextContent.make({ text: shown })];
        },
    });
const split = ({ content }: McpSchema.CallToolResult) => Array.partition(content, (block) => (block.type === 'text' ? Result.succeed(block.text) : Result.fail(block)));
const refused = ({ message }: McpSchema.InvalidParams) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [McpSchema.TextContent.make({ text: message })] }));
const place =
    (limit: number, sequence: number, routed: Routed, woken: boolean) =>
    (slot: HandleState): HandleState =>
        Option.match(routed, {
            onNone: () => slot,
            onSome: ({ notice, row, state = slot.state }) => {
                const items = UndefinedOr.match(row, {
                    onUndefined: () => slot.rows.items,
                    onDefined: RowChange.$match({
                        Shown: ({ row: shown }) => (slot.rows.items.some((item) => item.key === shown.key) ? Array.map(slot.rows.items, (item) => (item.key === shown.key ? shown : item)) : [...slot.rows.items, shown]),
                        Cleared: ({ key }) => Array.filter(slot.rows.items, (item) => item.key !== key),
                    }),
                });
                const rows = sameRows(items, slot.rows.items) ? slot.rows : { revision: slot.rows.revision + 1, items };
                const merged = UndefinedOr.match(notice, {
                    onUndefined: () => slot.notices,
                    onDefined: ({ text, push, key }) => {
                        const unread = Array.filter(slot.notices, (each) => !Option.exists(each.key, (held) => held === key));
                        const raised = HandlesApi.Notice.make({ sequence, text, push, wake: push && (woken || Array.isReadonlyArrayNonEmpty(slot.running)), key: Option.fromUndefinedOr(key) });
                        return Array.sortWith([...unread, raised], Struct.get('sequence'), Number.Order);
                    },
                });
                const gone = Number.max(merged.length - limit, 0);
                return state === slot.state && rows === slot.rows && merged === slot.notices ? slot : { ...slot, state, rows, dropped: slot.dropped + gone, notices: Array.drop(merged, gone) };
            },
        });
const claim =
    (after: number) =>
    (slot: HandleState): HandleState =>
        Array.match(slot.handed, {
            onEmpty: () => ({ ...slot, polls: slot.polls + 1 }),
            onNonEmpty: (handed) => ({ ...slot, polls: slot.polls + 1, handed: [], notices: Array.lastNonEmpty(handed).sequence === after ? slot.notices : Array.sortWith([...handed, ...slot.notices], Struct.get('sequence'), Number.Order) }),
        });
const hand =
    (turn: number, { rows, idle }: Pick<Parameters<Handles['Service']['poll']>[1], 'rows' | 'idle'>) =>
    (slot: HandleState): Option.Option<readonly [typeof HandlesApi.PollResult.Type, HandleState]> => {
        const notices = slot.inProgress > 0 || slot.polls !== turn ? [] : Array.filter(slot.notices, (each) => (idle ? each.wake : each.push));
        const next: HandleState = Array.isReadonlyArrayEmpty(notices) ? slot : { ...slot, handed: notices, notices: Array.difference(slot.notices, notices) };
        return next === slot && slot.polls === turn && slot.rows.revision <= rows ? Option.none() : Option.some([{ notices, rows: slot.rows }, next]);
    };
const applyHeld = (slot: HandleState): HandleState => (slot.inProgress > 1 ? slot : slot.held.reduce<HandleState>((next, routed) => routed(next), { ...slot, held: [] }));
const unchangedHandle = (before: HandleState | undefined, slot: HandleState) => STORED.every((field) => slot[field] === before?.[field]);
const formatCallExit = (exit: Exit.Exit<McpSchema.CallToolResult | McpSchema.InputRequired, McpSchema.InternalError>) =>
    Exit.match(exit, {
        onSuccess: (result) => (Schema.is(McpSchema.InputRequired)(result) ? McpSchema.CallToolResult.make({ isError: true, content: [McpSchema.TextContent.make({ text: 'client input: asked, call the tool again' })] }) : result),
        onFailure: (cause) =>
            Cause.hasInterruptsOnly(cause)
                ? McpSchema.CallToolResult.make({ content: [McpSchema.TextContent.make({ text: 'interrupted, server restarted, outcome unread' })] })
                : McpSchema.CallToolResult.make({ isError: true, content: Array.map(Cause.prettyErrors(cause), ({ message }) => McpSchema.TextContent.make({ text: message })) }),
    });
const finish =
    (limit: number, sequence: number, { call, tool }: Pick<HandleState['running'][number], 'call' | 'tool'>, exit: Exit.Exit<McpSchema.CallToolResult | McpSchema.InputRequired, McpSchema.InternalError>) =>
    (slot: HandleState): HandleState => {
        const result = formatCallExit(exit);
        const [texts, blocks] = split(result);
        const line = new Row({ head: ['finished'], value: `call ${call} ${tool}`, facts: [...(blocks.length > 0 ? [Report.format.count(blocks.length, { one: 'block', other: 'blocks' })] : []), ...(result.isError === true ? ['failed'] : []), ...texts] });
        return place(limit, sequence, Option.some({ notice: { text: Report.text(new Report({ rows: [line], budget: globalThis.Number.POSITIVE_INFINITY })), push: true } }), true)({ ...slot, running: Array.filter(slot.running, (each) => each.call !== call), blocks: [...slot.blocks, ...blocks] });
    };
const endCall = (row: TxSubscriptionRef.TxSubscriptionRef<HandleState>, limit: number, numbered: Effect.Effect<number>, settled: TxRef.TxRef<CallEnd>, change: Partial<CallEnd>) =>
    Effect.tx(
        Effect.gen(function* () {
            const before = yield* TxRef.get(settled);
            const after = { ...before, ...change };
            yield* TxRef.set(settled, after);
            yield* Option.match(
                Option.filter(Option.all({ exit: after.exit, own: after.detached }), () => Option.isNone(before.exit) || Option.isNone(before.detached)),
                {
                    onNone: () =>
                        TxSubscriptionRef.update(row, (slot) =>
                            Option.match(
                                Option.filter(after.detached, (own) => Option.isNone(after.exit) && !slot.running.includes(own)),
                                { onNone: () => slot, onSome: (own) => ({ ...slot, running: [...slot.running, own] }) },
                            ),
                        ),
                    onSome: ({ exit, own }) => Effect.flatMap(numbered, (sequence) => TxSubscriptionRef.update(row, finish(limit, sequence, own, exit))),
                },
            );
        }),
    );
const noticeCount = (amount: number) => Report.format.count(amount, { one: 'notice', other: 'notices' });
const composeResult = Effect.fnUntraced(function* (outcome: McpSchema.CallToolResult, { row, issued, started, budget }: { readonly row: TxSubscriptionRef.TxSubscriptionRef<HandleState>; readonly issued: Option.Option<Row>; readonly started: HandleState['running'][number]; readonly budget: number }) {
    const taken = yield* TxSubscriptionRef.modify(row, (held) => {
        const slot = applyHeld(held);
        const runs = Array.match(slot.notices, { onEmpty: Array.empty, onNonEmpty: (all) => Array.groupWith(all, (left, right) => left.text === right.text) });
        const [, fitted] = Array.mapAccum(runs, budget, (left, run, index) => {
            const line = [Array.headNonEmpty(run).text, ...(run.length > 1 ? [Report.format.count(run.length, { other: 'times' })] : [])].join(', ').replaceAll('\n', '\n  ');
            return [left - line.length - 1, index === 0 || left > line.length ? Result.succeed(line) : Result.fail(run)];
        });
        const [shown, deferred] = Array.separate(fitted);
        const later = deferred.flat();
        return [
            { dropped: slot.dropped, shown, later: later.length, blocks: slot.blocks, notices: Array.difference(slot.notices, later), running: slot.running },
            { ...slot, dropped: 0, notices: later, blocks: [] },
        ];
    });
    yield* Effect.addFinalizer((exit) =>
        Exit.hasInterrupts(exit) ? TxSubscriptionRef.update(row, (slot) => ({ ...slot, dropped: slot.dropped + taken.dropped, notices: Array.sortWith([...taken.notices, ...slot.notices], Struct.get('sequence'), Number.Order), blocks: [...taken.blocks, ...slot.blocks] })) : Effect.void,
    );
    const [texts, blocks] = split(outcome);
    const leading = [
        ...Option.toArray(issued),
        ...(taken.dropped > 0 ? [new Row({ head: ['dropped'], value: noticeCount(taken.dropped) })] : []),
        ...taken.shown.map((shown) => new Row({ head: [shown] })),
        ...(taken.later > 0 ? [new Row({ head: ['more'], value: noticeCount(taken.later) })] : []),
        ...(taken.running.includes(started) ? [new Row({ head: ['early'], value: `call ${started.call} ${started.tool} keeps running` })] : []),
        ...Array.match(
            Array.filter(taken.running, (each) => each !== started),
            { onEmpty: Array.empty, onNonEmpty: (calls) => [new Row({ head: ['pending'], value: Report.format.list(Array.map(calls, (each) => `call ${each.call} ${each.tool}`)) })] },
        ),
    ];
    const text = [...Array.match(leading, { onEmpty: Array.empty, onNonEmpty: (rows) => [Report.text(new Report({ rows, budget: globalThis.Number.POSITIVE_INFINITY }))] }), ...(Array.isReadonlyArrayNonEmpty(leading) && Array.isReadonlyArrayNonEmpty(texts) ? [''] : []), ...texts];
    return McpSchema.CallToolResult.make({ ...outcome, content: [...Array.match(text, { onEmpty: () => [], onNonEmpty: (lines) => [McpSchema.TextContent.make({ text: lines.join('\n') })] }), ...blocks, ...taken.blocks] });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Handle, Handles };
