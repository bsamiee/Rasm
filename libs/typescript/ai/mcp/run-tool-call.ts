import { Array, Cause, Clock, Context, Deferred, Effect, Exit, Fiber, FiberSet, Formatter, Match, Number, Option, RcMap, Record, Redacted, Ref, Result, Schema, Stream, Struct, SubscriptionRef, TxRef, TxSubscriptionRef, UndefinedOr } from 'effect';
import { McpSchema } from 'effect/ai';
import { Jwt } from 'effect/jose';
import { Handle } from '#/handle';
import type { HandleState } from '#/handle-state';
import type { openServerState } from '#/server-state';
import { ToolCall } from '#/tool-call';

// --- [TYPES] ---------------------------------------------------------------------------

type Outcome = McpSchema.CallToolResult | McpSchema.InputRequired;
type State = Effect.Success<ReturnType<typeof openServerState>>;
type HandleRef = TxSubscriptionRef.TxSubscriptionRef<HandleState>;
type RunningCall = HandleState['running'][number];
interface CallEnd {
    readonly exit: Option.Option<Exit.Exit<Outcome, McpSchema.InternalError | Cause.NoSuchElementError>>;
    readonly detached: Option.Option<RunningCall>;
}

const Resumed = Schema.Struct({ handle: Schema.String, issued: Schema.Boolean, state: Schema.OptionFromOptionalKey(Schema.String), aud: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeProgressToken = Schema.decodeUnknownOption(McpSchema.ProgressToken);
const isInputRequired = Schema.is(McpSchema.InputRequired);
const isInvalidParams = Schema.is(McpSchema.InvalidParams);
const isJsonObject = Schema.is(Schema.JsonObject);
const isUuidV7 = Schema.is(Schema.String.check(Schema.isUUID(7)));

const textBlock = (text: string) => McpSchema.TextContent.make({ text });

const handleOf = (id: string, ref: HandleRef): Handle['Service'] => ({
    id,
    get: (key) => Effect.map(TxSubscriptionRef.get(ref), ({ values }) => Context.get(values, key)),
    set: (key, value) => TxSubscriptionRef.update(ref, (state) => state.with({ values: Context.add(state.values, key, value) })),
    update: (key, change) => TxSubscriptionRef.update(ref, (state) => state.with({ values: Context.add(state.values, key, change(Context.get(state.values, key))) })),
    modify: (key, change) =>
        TxSubscriptionRef.modify(ref, (state) => {
            const [result, next] = change(Context.get(state.values, key));
            return [result, state.with({ values: Context.add(state.values, key, next) })];
        }),
});

const openHandle = ({ handles, random }: State, wanted: Option.Option<string>) =>
    Option.match(wanted, {
        onNone: () => Effect.flatMap(random.uuidV7(), (id) => RcMap.get(handles, id)),
        onSome: (id) =>
            Effect.flatMap(
                RcMap.getOption(handles, id),
                Option.match({
                    onSome: Effect.succeed,
                    onNone: () =>
                        Effect.succeed(id).pipe(
                            Effect.filterOrFail(isUuidV7, () => McpSchema.InvalidParams.make({ message: `handle ${id}: not issued here, omit handle for a new one` })),
                            Effect.flatMap((expired) => RcMap.get(handles, expired)),
                        ),
                }),
            ),
    });

const endCall = Effect.fnUntraced(function* ({ limit, nextSequence }: State, { ref, callEnd }: { readonly ref: HandleRef; readonly callEnd: TxRef.TxRef<CallEnd> }, change: Partial<CallEnd>) {
    const before = yield* TxRef.get(callEnd);
    const after = { ...before, ...change };
    yield* TxRef.set(callEnd, after);
    yield* Match.value({ ...after, isFirstEnd: Option.isNone(before.exit) || Option.isNone(before.detached) }).pipe(
        Match.when({ exit: Option.isSome, detached: Option.isSome, isFirstEnd: true }, ({ exit, detached }) =>
            Exit.isFailure(exit.value) && Option.exists(Cause.findErrorOption(exit.value.cause), Cause.isNoSuchElementError)
                ? TxSubscriptionRef.update(ref, (state) => state.without(detached.value.call))
                : Effect.flatMap(nextSequence, (sequence) => TxSubscriptionRef.update(ref, (state) => state.finish(detached.value, exit.value, { sequence, limit }))),
        ),
        Match.when({ exit: Option.isNone, detached: Option.isSome }, ({ detached }) => TxSubscriptionRef.update(ref, (state) => (state.running.includes(detached.value) ? state : state.with({ running: [...state.running, detached.value] })))),
        Match.orElse(() => Effect.void),
    );
}, Effect.tx);

const mergeResult = ({ content, ...result }: McpSchema.CallToolResult, serverFields: Record.ReadonlyRecord<string, Schema.Json>, blocks: readonly McpSchema.ContentBlock[]) =>
    Option.match(Option.liftPredicate(result.structuredContent, isJsonObject), {
        onNone: () => {
            const [kept, failure] = Array.partition(content, (block) => (result.isError === true && block.type === 'text' ? Result.fail(block.text) : Result.succeed(block)));
            const opening = textBlock(Formatter.formatJson({ ...(Array.isArrayNonEmpty(failure) && { failure: failure.join('\n') }), ...serverFields }));
            return McpSchema.CallToolResult.make({ ...result, content: Record.isEmptyReadonlyRecord(serverFields) ? [...content, ...blocks] : [opening, ...kept, ...blocks] });
        },
        onSome: (stated) => {
            const mirrored = Formatter.formatJson(stated);
            const structuredContent = { ...serverFields, ...stated };
            return McpSchema.CallToolResult.make({ ...result, structuredContent, content: [textBlock(Formatter.formatJson(structuredContent)), ...content.filter((block) => block.type !== 'text' || block.text !== mirrored), ...blocks] });
        },
    });

const runToolCall = <E extends McpSchema.InternalError | Cause.NoSuchElementError>(
    server: State,
    { tool, payload, invoke }: { readonly tool: string; readonly payload: Record.ReadonlyRecord<string, unknown>; readonly invoke: (given: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<Outcome, E, McpSchema.McpRequestContext> },
): Effect.Effect<Outcome, E, McpSchema.McpRequestContext> =>
    Effect.gen(function* () {
        const [argument, request] = yield* Effect.all([Effect.mapError(Schema.decodeEffect(server.argument)(payload), ({ issue }) => ToolCall.invalidParams(issue)), McpSchema.McpRequestContext]);
        const resumed = yield* Option.fromUndefinedOr(request.requestState).pipe(
            Option.map((sealed) =>
                Jwt.decrypt(Resumed, sealed, server.key, { audience: tool }).pipe(Effect.mapBoth({ onFailure: () => McpSchema.InvalidParams.make({ message: 'requestState: not issued for this tool here, call again without it' }), onSuccess: Struct.get('claims') }), Effect.provideContext(server.crypto)),
            ),
            Effect.transposeOption,
        );
        const wanted = Option.firstSomeOf([Option.map(resumed, Struct.get('handle')), Option.fromUndefinedOr(argument.handle)]);
        const { id, state: ref, fibers } = yield* openHandle(server, wanted);
        const call = yield* Effect.acquireRelease(
            Effect.flatMap(Clock.currentTimeMillis, (used) => TxSubscriptionRef.modify(ref, (state): [number, HandleState] => [state.calls + 1, state.with({ calls: state.calls + 1, used, inProgress: state.inProgress + 1 })])),
            () => Effect.flatMap(Clock.currentTimeMillis, (used) => TxSubscriptionRef.update(ref, (state) => (state.inProgress > 1 ? state : state.settle()).with({ used, inProgress: state.inProgress - 1 }))),
        );
        const issued = call === 1 || Option.exists(resumed, Struct.get('issued')) ? Option.some(id) : Option.none();
        const [added, pace, early, callEnd] = yield* Effect.all([Ref.make(Array.empty<McpSchema.ContentBlock>()), SubscriptionRef.make({ last: -1, offset: 0 }), SubscriptionRef.make(Array.empty<Stream.Stream<Schema.Json>>()), TxRef.make<CallEnd>({ exit: Option.none(), detached: Option.none() })]);

        // --- [RUN]

        const token = decodeProgressToken(request.requestMetadata?.progressToken);
        const notify = (report: Parameters<(typeof ToolCall)['Service']['progress']>[0]) =>
            token.pipe(
                Option.map((progressToken) => server.server.notifications['notifications/progress']({ progressToken, ...report })),
                Effect.transposeOption,
                Effect.asVoid,
            );
        const handle = handleOf(id, ref);
        const fiber = yield* Effect.zipWith(invoke(Record.remove(payload, 'handle')), Ref.get(added), (outcome, blocks) => (isInputRequired(outcome) ? outcome : McpSchema.CallToolResult.make({ ...outcome, content: [...outcome.content, ...blocks] }))).pipe(
            Effect.provideService(ToolCall, {
                call,
                addContent: (block) => Ref.update(added, Array.append(block)),
                progress: (report) => SubscriptionRef.modify(pace, ({ offset }) => [Struct.evolve(report, { progress: Number.sum(offset), total: UndefinedOr.map(Number.sum(offset)) }), { last: report.progress + offset, offset }]).pipe(Effect.flatMap(notify)),
                returnEarly: (ends) => SubscriptionRef.update(early, Array.append(ends)),
                awaitRunning: Effect.flatMap(TxSubscriptionRef.get(ref), ({ running }) =>
                    Effect.forEach(
                        running.filter((each) => each.call < call),
                        (each) => Fiber.await(each.fiber).pipe(Effect.raceFirst(Stream.runHead(each.ends))),
                        { concurrency: 'unbounded', discard: true },
                    ),
                ),
            }),
            Effect.provideService(Handle, handle),
            Effect.provideService(Handle.current, Option.some(handle)),
            Effect.updateService(McpSchema.McpRequestContext, (context) => ({ ...context, requestState: resumed.pipe(Option.flatMap(Struct.get('state')), Option.getOrUndefined) })),
            Effect.scoped,
            Effect.onExit((exit) => endCall(server, { ref, callEnd }, { exit: Option.some(exit) })),
            FiberSet.run(fibers),
        );
        const ends = SubscriptionRef.changes(early).pipe(Stream.switchMap((streams) => Stream.mergeAll(streams, { concurrency: 'unbounded' })));
        const running: RunningCall = { call, tool, fiber, ends };
        const detach = endCall(server, { ref, callEnd }, { detached: Option.some(running) });
        yield* Effect.addFinalizer((exit) => Effect.andThen(detach, fiber.pipe(Fiber.interrupt, Effect.when(Deferred.isDone(server.draining)))).pipe(Effect.when(exit.pipe(Exit.hasInterrupts, Effect.succeed)), Effect.asVoid));

        // --- [ANSWER]

        const keepAlive = pace.pipe(
            SubscriptionRef.changes,
            Stream.debounce(server.reportWithin),
            Stream.runForEach(() => SubscriptionRef.updateAndGet(pace, Struct.evolve({ last: Number.increment, offset: Number.increment })).pipe(Effect.flatMap(({ last }) => notify({ progress: last })))),
            Effect.andThen(Effect.never),
        );
        const earlyReason = yield* Fiber.await(fiber).pipe(
            Effect.as(Option.none<Option.Option<Schema.Json>>()),
            Effect.raceFirst(Stream.runHead(ends).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.never, onSome: Effect.succeed })), Effect.timeoutOption(server.answerWithin), Effect.asSome)),
            Effect.raceFirst(Option.isSome(token) ? keepAlive : Effect.never),
            Effect.interruptible,
        );
        yield* Option.isSome(earlyReason) ? detach : Effect.void;
        const forget = Option.isNone(wanted) ? RcMap.invalidate(server.handles, id) : TxSubscriptionRef.update(ref, (state) => state.with({ calls: Number.max(state.calls - 1, 0) }));
        const outcome = yield* Option.match(earlyReason, { onNone: () => Effect.tapError(Fiber.join(fiber), (error) => (Cause.isNoSuchElementError(error) ? forget : Effect.void)), onSome: () => Effect.succeed(McpSchema.CallToolResult.make({ content: [], structuredContent: {} })) });
        const seal = Effect.fnUntraced(function* ({ inputRequests, requestState }: McpSchema.InputRequired) {
            const sealed = yield* Jwt.encrypt(Resumed, { handle: id, issued: Option.isSome(issued), state: Option.fromUndefinedOr(requestState), aud: tool }, server.key).pipe(Effect.provideContext(server.crypto), Effect.orDie);
            return McpSchema.InputRequired.make({ inputRequests, requestState: Redacted.value(sealed) });
        });
        const lead = Effect.fnUntraced(function* (result: McpSchema.CallToolResult) {
            const delivered = yield* TxSubscriptionRef.modify(ref, (state): [HandleState, HandleState] => {
                const settled = state.settle();
                return [settled, settled.with({ dropped: 0, notices: [], blocks: [] })];
            });
            const serverFields = Record.getSomes<string, Schema.Json>({
                handle: issued,
                droppedNotices: Option.liftPredicate(delivered.dropped, Number.isGreaterThan(0)),
                notices: Option.liftPredicate(delivered.notices.map(Struct.get('event')), Array.isReadonlyArrayNonEmpty),
                early: Option.map(earlyReason, (reason) => ({ call, tool, ...Record.getSomes({ reason }) })),
                running: Option.liftPredicate(delivered.running.filter((each) => each !== running).map(Struct.pick(['call', 'tool'])), Array.isReadonlyArrayNonEmpty),
            });
            return mergeResult(result, serverFields, delivered.blocks);
        });
        return yield* isInputRequired(outcome) ? seal(outcome) : lead(outcome);
    }).pipe(
        Effect.catchIf(isInvalidParams, ({ message }) => Effect.succeed(McpSchema.CallToolResult.make({ isError: true, content: [textBlock(message)] }))),
        Effect.uninterruptible,
        Effect.scoped,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { runToolCall };
