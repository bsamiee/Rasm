import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Arbitrary, Context, DateTime, Deferred, Duration, Effect, Exit, Fiber, FileSystem, Formatter, Layer, Option, Queue, Schema, Scope, Stream, Struct } from 'effect';
import { McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { KeyValueStore } from 'effect/persistence';
import { TestClock, TestConsole } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [VALUES] --------------------------------------------------------------------------

const RETENTION = 10;

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, reason: Schema.Json }), running: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const Count = Context.Reference<number>('test/mcp/count', { defaultValue: () => 0 });
const Label = Context.Reference<string>(Count.key, { defaultValue: () => 'none' });
const Step = Schema.TaggedUnion({ Call: { count: Schema.Int.check(Schema.isGreaterThan(0)) }, Wait: { seconds: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: RETENTION + 2 })) }, Restart: { stopped: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: RETENTION + 2 })), reboots: Schema.Boolean } });
const Jobs = Toolkit.make(
    Tool.make('work', { success: Schema.String }),
    Tool.make('set_count', { parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [Handle] }),
    Tool.make('swap_count', { description: 'Answers the count it replaces', parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [Handle] }),
    Tool.make('get_count', { success: Schema.Int, dependencies: [Handle] }),
    Tool.make('get_id', { success: Schema.String, dependencies: [Handle] }),
    Tool.make('ask_input', { success: Schema.String, failure: McpSchema.InputRequired, dependencies: [McpSchema.McpRequestContext] }),
);
const Labels = Toolkit.make(Tool.make('set_label', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String, dependencies: [Handle] }));

// --- [FIXTURES] ------------------------------------------------------------------------

const jobs = Effect.fnUntraced(function* () {
    const [ended, started, finalized] = yield* Effect.all([Queue.unbounded<string>(), Deferred.make<void>(), Deferred.make<void>()]);
    const registrations = Server.toolkit(Jobs).pipe(
        Layer.provide(
            Jobs.toLayer({
                work: Effect.fnUntraced(function* () {
                    const call = yield* ToolCall;
                    yield* call.returnEarly(Stream.fromQueue(ended));
                    yield* Deferred.succeed(started, undefined);
                    return yield* Effect.never.pipe(Effect.ensuring(Deferred.succeed(finalized, undefined)));
                }),
                set_count: ({ count }) => Handle.use(({ set }) => set(Count, count)).pipe(Effect.as(count)),
                swap_count: ({ count }) => Handle.use(({ modify }) => modify(Count, (held) => [held, count])),
                get_count: () => Handle.use(({ get }) => get(Count)),
                get_id: () => Handle.useSync(({ id }) => id),
                ask_input: () => Effect.flatMap(McpSchema.McpRequestContext, ({ requestState }) => (requestState === undefined ? Effect.fail(McpSchema.InputRequired.make({ requestState: 'draft approved' })) : Effect.succeed(requestState))),
            }),
        ),
        Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist(Count, Schema.Int)))),
    );
    return { registrations, ended, started, finalized };
});
const opened = FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()).pipe(Effect.map((folder) => KeyValueStore.layerFileSystem(folder).pipe(Layer.provide(layer), Layer.orDie)));

// --- [TESTS] ---------------------------------------------------------------------------

describe('persistent handles', () => {
    it.live(
        'restores a handle value and the sealed request state after reopening the same persisted server',
        Effect.fnUntraced(function* () {
            const store = yield* opened;
            const reopened = Effect.flatMap(jobs(), (job) => SampleServer.connect(job.registrations, { protocol: McpProtocol.v2026_07_28, store }));
            const created = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* reopened;
                    const count = yield* client.callTool({ name: 'set_count', arguments: { count: 17 } });
                    const [line, value] = SampleServer.lines(count);
                    const handle = yield* Effect.fromOption(SampleServer.readHandle(line));
                    const asked = yield* Effect.flip(client.callTool({ name: 'ask_input', arguments: { handle } }));
                    const sealed = yield* Option.liftPredicate(asked, Schema.is(McpSchema.InputRequired)).pipe(Option.flatMapNullishOr(Struct.get('requestState')), Effect.fromOption);
                    assert.deepStrictEqual([count.isError, value], [false, '17']);
                    return { handle, sealed };
                }),
            );
            const { client } = yield* reopened;
            const restored = yield* client.callTool({ name: 'get_count', arguments: { handle: created.handle } });
            const resumed = yield* client.callTool({ name: 'ask_input', arguments: {}, requestState: created.sealed });
            assert.deepStrictEqual([restored.isError, SampleServer.lines(restored), resumed.isError, SampleServer.lines(resumed)], [false, ['17'], false, ['draft approved']]);
        }, Effect.provide(layer)),
    );

    it.live(
        'interrupts a detached call at shutdown, and reports it once after a restart',
        Effect.fnUntraced(function* () {
            const store = yield* opened;
            const job = yield* jobs();
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* SampleServer.connect(job.registrations, { store });
                    const started = yield* Effect.fromOption(SampleServer.readHandle(SampleServer.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 41 } }))[0]));
                    const detached = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle: started } }));
                    yield* job.started.pipe(Deferred.await, Effect.raceFirst(Fiber.join(detached)));
                    yield* Queue.offer(job.ended, 'shutdown pending');
                    assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(SampleServer.lines(yield* Fiber.join(detached))[0]), { early: { call: 2, tool: 'work', reason: 'shutdown pending' } });
                    return started;
                }),
            );
            assert.isTrue(yield* Deferred.isDone(job.finalized));
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { store });
            const [line, count] = SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(line), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '41']);
            assert.deepStrictEqual(SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } })), ['41']);
        }, Effect.provide(layer)),
    );

    it.effect.prop('keeps a value for its retention after the last call, whatever restarts between, and ends the handle then without a call', { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 10 }) }, ({ steps }) =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const [scope, memory] = yield* Effect.all([Effect.scope, Layer.build(KeyValueStore.layerMemory)]);
                const open = Effect.fnUntraced(function* (endedBefore?: DateTime.DateTime) {
                    const own = yield* Scope.fork(scope);
                    const session = yield* SampleServer.connect((yield* jobs()).registrations, { store: Layer.succeedContext(memory), retention: Duration.seconds(RETENTION), endedBefore }).pipe(Scope.provide(own));
                    return { ...session, close: Scope.close(own, Exit.void) };
                });
                const first = yield* open();
                const handle = yield* Effect.fromOption(SampleServer.readHandle(SampleServer.lines(yield* first.client.callTool({ name: 'get_count', arguments: {} }))[0]));
                yield* Effect.reduce(
                    steps,
                    () => ({ session: first, count: 0, left: RETENTION }),
                    Effect.fnUntraced(function* (held, step) {
                        const next = yield* Step.match(step, {
                            Call: ({ count }) =>
                                Effect.map(held.session.client.callTool({ name: 'swap_count', arguments: { count, handle } }), (answer) => {
                                    assert.strictEqual(SampleServer.lines(answer).at(-1), `${held.count}`);
                                    return { ...held, count, left: RETENTION };
                                }),
                            Wait: ({ seconds }) => Effect.as(TestClock.adjust(Duration.seconds(seconds)), { ...held, left: held.left - seconds }),
                            Restart: Effect.fnUntraced(function* ({ stopped, reboots }) {
                                yield* held.session.close;
                                yield* TestClock.adjust(Duration.seconds(stopped));
                                return { ...held, session: yield* open(reboots ? yield* DateTime.now : undefined), left: reboots ? 0 : held.left - stopped };
                            }),
                        });
                        yield* settle;
                        const alive = next.left > 0;
                        assert.deepStrictEqual(yield* Stream.runHead(next.session.server.states(Count)), Option.some(alive ? [next.count] : []));
                        return { ...next, count: alive ? next.count : 0 };
                    }),
                );
            }),
        ),
    );

    it.effect.each([
        { condition: 'ends after it', waited: 0 },
        { condition: 'drops its own idle copy after it ended', waited: 9 },
    ])('keeps what a server changed last where another one over the same store $condition', ({ waited }) =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const [scope, memory] = yield* Effect.all([Effect.scope, Layer.build(KeyValueStore.layerMemory)]);
                const open = Effect.fnUntraced(function* () {
                    const own = yield* Scope.fork(scope);
                    const { client, server } = yield* SampleServer.connect((yield* jobs()).registrations, { store: Layer.succeedContext(memory), retention: Duration.seconds(RETENTION) }).pipe(Scope.provide(own));
                    return { counts: Stream.runHead(server.states(Count)), ask: (name: 'get_count' | 'set_count', given: Schema.JsonObject) => client.callTool({ name, arguments: given }).pipe(Effect.map(SampleServer.lines), Effect.tap(settle)), close: Scope.close(own, Exit.void) };
                });
                const first = yield* open();
                const [line] = yield* first.ask('set_count', { count: 1 });
                const handle = yield* Effect.fromOption(SampleServer.readHandle(line));
                const second = yield* open();
                assert.deepStrictEqual(yield* second.counts, Option.some([1]));
                yield* TestClock.adjust(Duration.seconds(2));
                yield* first.ask('set_count', { count: 2, handle });
                yield* first.close;
                yield* TestClock.adjust(Duration.seconds(waited));
                yield* settle;
                yield* second.close;
                assert.deepStrictEqual(yield* (yield* open()).ask('get_count', { handle }), ['2']);
            }),
        ),
    );

    it.live(
        'keeps the newest state where an earlier write is still under way at shutdown',
        Effect.fnUntraced(function* () {
            const [store, started, release] = yield* Effect.all([opened, Deferred.make<void>(), Deferred.make<void>()]);
            const stalled = Layer.effect(
                KeyValueStore.KeyValueStore,
                Effect.map(KeyValueStore.KeyValueStore, (files) => ({
                    ...files,
                    set: (key: string, value: string | Uint8Array) =>
                        key.includes('/handle/') ? Deferred.isDone(started).pipe(Effect.flatMap((later) => (later ? files.set(key, value) : Deferred.succeed(started, undefined).pipe(Effect.andThen(Deferred.await(release)), Effect.andThen(files.set(key, value)))))) : files.set(key, value),
                })),
            ).pipe(Layer.provide(store));
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { store: stalled });
                    yield* Effect.addFinalizer(() => Deferred.succeed(release, undefined).pipe(Effect.delay('50 millis'), Effect.forkDetach, Effect.asVoid));
                    const [line] = SampleServer.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 1 } }));
                    const issued = yield* Effect.fromOption(SampleServer.readHandle(line));
                    yield* SampleServer.withDeadline(Deferred.await(started), 'the first call is not written');
                    yield* client.callTool({ name: 'set_count', arguments: { count: 2, handle: issued } });
                    return issued;
                }),
            );
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { store });
            assert.deepStrictEqual(SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } })), ['2']);
        }, Effect.provide(layer)),
    );

    it.effect(
        'starts a handle from its default, and warns, when the stored value no longer fits the schema under the same key',
        Effect.fnUntraced(function* () {
            const store = yield* opened;
            const writer = Server.toolkit(Labels).pipe(Layer.provide(Labels.toLayer({ set_label: ({ value }) => Handle.use(({ set }) => set(Label, value)).pipe(Effect.as(value)) })), Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist(Label, Schema.String)))));
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* SampleServer.connect(writer, { store });
                    const [line] = SampleServer.lines(yield* client.callTool({ name: 'set_label', arguments: { value: 'not-an-integer' } }));
                    return yield* Effect.fromOption(SampleServer.readHandle(line));
                }),
            );
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { store });
            const reopened = yield* client.callTool({ name: 'get_count', arguments: { handle } });
            assert.deepStrictEqual([reopened.isError, SampleServer.lines(reopened)], [false, ['0']]);
            assert.include(Formatter.format(yield* TestConsole.logLines), 'stored value unreadable, default kept');
        }, Effect.provide(layer)),
    );

    it.effect(
        'names itself to the tool that runs under it',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations);
            const [line, id] = SampleServer.lines(yield* client.callTool({ name: 'get_id', arguments: {} }));
            assert.deepStrictEqual(SampleServer.readHandle(line), Option.fromUndefinedOr(id));
        }),
    );
});
