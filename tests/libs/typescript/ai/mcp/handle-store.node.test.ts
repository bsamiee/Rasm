import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Context, Deferred, Duration, Effect, Fiber, FiberDiagnostics, FileSystem, Layer, Option, Queue, Schema, Stream, Struct } from 'effect';
import { McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, ended: Schema.Json }), pending: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const Count = Context.Reference<number>('test/mcp/count', { defaultValue: () => 0 });
const Label = Context.Reference<string>('test/mcp/label', { defaultValue: () => 'none' });
const Jobs = Toolkit.make(
    Tool.make('work', { success: Schema.String }),
    Tool.make('set_count', { parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [ServerHandle] }),
    Tool.make('get_count', { success: Schema.Int, dependencies: [ServerHandle] }),
    Tool.make('ask_input', { success: Schema.String, failure: Schema.ErrorInstance(), dependencies: [McpSchema.McpRequestContext] }),
);
const Labels = Toolkit.make(Tool.make('set_label', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String, dependencies: [ServerHandle] }));

// --- [FIXTURES] ------------------------------------------------------------------------

const jobs = Effect.fnUntraced(function* () {
    const [ended, started, done] = yield* Effect.all([Queue.unbounded<string>(), Deferred.make<void>(), Deferred.make<string>()]);
    const registrations = Layer.effectDiscard(ToolCall.register(Jobs)).pipe(
        Layer.provide(
            Jobs.toLayer({
                work: Effect.fnUntraced(function* () {
                    const call = yield* ToolCall;
                    yield* call.returnEarly(Stream.fromQueue(ended));
                    yield* Deferred.succeed(started, undefined);
                    return yield* Deferred.await(done);
                }),
                set_count: ({ count }) => ServerHandle.use(({ set }) => set(Count, count)).pipe(Effect.as(count)),
                get_count: () => ServerHandle.use(({ get }) => get(Count)),
                ask_input: () => Effect.flatMap(McpSchema.McpRequestContext, ({ requestState }) => (requestState === undefined ? ToolCall.use(({ input }) => input(McpSchema.InputRequired.make({ requestState: 'draft approved' }))) : Effect.succeed(requestState))),
            }),
        ),
        Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist('count', Count, Schema.Int)))),
    );
    return { registrations, ended, started };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('persistent handles', () => {
    it.live(
        'restores a handle value and the sealed request state after reopening the same persisted server',
        Effect.fnUntraced(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const reopened = Effect.flatMap(jobs(), (job) => SampleServer.connect(job.registrations, { protocol: McpProtocol.v2026_07_28, state }));
            const created = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* reopened;
                    const count = yield* client.callTool({ name: 'set_count', arguments: { count: 17 } });
                    const [line, value] = SampleServer.lines(count);
                    const handle = yield* Effect.fromOption(SampleServer.issued(line));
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
        'restores the interrupted detached call notice and consumes it once after shutdown and restart',
        Effect.fnUntraced(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const { client } = yield* SampleServer.connect(job.registrations, { state });
                    const started = yield* Effect.fromOption(SampleServer.issued(SampleServer.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 41 } }))[0]));
                    const detached = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle: started } }));
                    yield* job.started.pipe(Deferred.await, Effect.raceFirst(Fiber.join(detached)));
                    yield* Queue.offer(job.ended, 'shutdown pending');
                    assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(SampleServer.lines(yield* Fiber.join(detached))[0]), { early: { call: 2, tool: 'work', ended: 'shutdown pending' } });
                    return started;
                }),
            );
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { state });
            const [line, count] = SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(line), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '41']);
            assert.deepStrictEqual(SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } })), ['41']);
        }, Effect.provide(layer)),
    );

    it.effect.each([
        { idle: '4 seconds', stopped: '5 seconds', count: '29' },
        { idle: '4 seconds', stopped: '6 seconds', count: '0' },
        { idle: '9 seconds', stopped: '1 seconds', count: '0' },
    ] as const)('counts $idle idle and $stopped stopped against a retention of 10 seconds', ({ idle, stopped, count }) =>
        Effect.gen(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const opened = Effect.flatMap(jobs(), (job) => SampleServer.connect(job.registrations, { state, retention: Duration.seconds(10) }));
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* opened;
                    const [line] = SampleServer.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 29 } }));
                    yield* TestClock.adjust(idle);
                    return yield* Effect.fromOption(SampleServer.issued(line));
                }),
            );
            yield* TestClock.adjust(stopped);
            const { client } = yield* opened;
            assert.strictEqual(SampleServer.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } })).at(-1), count);
        }).pipe(Effect.scoped, Effect.provide(layer)),
    );

    it.effect(
        'ends a restored handle nobody uses when its retention since the last call is over',
        Effect.fnUntraced(function* () {
            const diagnostics = yield* FiberDiagnostics.make();
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const opened = Effect.flatMap(jobs(), (job) => SampleServer.connect(job.registrations, { state, retention: Duration.seconds(10) }));
            const handle = yield* Effect.scoped(Effect.flatMap(opened, ({ client }) => client.callTool({ name: 'set_count', arguments: { count: 29 } }))).pipe(Effect.flatMap((set) => Effect.fromOption(SampleServer.issued(SampleServer.lines(set)[0]))));
            yield* TestClock.adjust('4 seconds');
            const value = yield* opened.pipe(
                Effect.flatMap(({ client }) =>
                    TestClock.adjust('6 seconds').pipe(
                        Effect.andThen(FiberDiagnostics.settle(diagnostics)),
                        Effect.andThen(client.callTool({ name: 'get_count', arguments: { handle } })),
                    ),
                ),
                Effect.scoped,
                Effect.withSupervisor(diagnostics),
            );
            assert.strictEqual(SampleServer.lines(value).at(-1), '0');
        }, Effect.provide(layer)),
    );

    it.effect(
        'removes an idle-expired handle from persistent storage so reopening starts from the default state',
        Effect.fnUntraced(function* () {
            const diagnostics = yield* FiberDiagnostics.make();
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const { client } = yield* SampleServer.connect(job.registrations, { state, retention: Duration.seconds(10) });
                    const [line] = SampleServer.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 29 } }));
                    const issued = yield* Effect.fromOption(SampleServer.issued(line));
                    yield* TestClock.adjust('10 seconds');
                    yield* FiberDiagnostics.settle(diagnostics);
                    return issued;
                }),
            ).pipe(Effect.withSupervisor(diagnostics));

            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { state });
            const renewed = yield* client.callTool({ name: 'get_count', arguments: { handle } });
            const [issued, ...value] = SampleServer.lines(renewed);
            assert.deepStrictEqual([renewed.isError, SampleServer.issued(issued), value], [false, Option.some(handle), ['0']]);
        }, Effect.provide(layer)),
    );

    it.live(
        'starts a handle from its default when the stored value no longer fits the schema under the same key',
        Effect.fnUntraced(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const writer = Layer.effectDiscard(ToolCall.register(Labels)).pipe(Layer.provide(Labels.toLayer({ set_label: ({ value }) => ServerHandle.use(({ set }) => set(Label, value)).pipe(Effect.as(value)) })), Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist('count', Label, Schema.String)))));
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* SampleServer.connect(writer, { state });
                    const [line] = SampleServer.lines(yield* client.callTool({ name: 'set_label', arguments: { value: 'not-an-integer' } }));
                    return yield* Effect.fromOption(SampleServer.issued(line));
                }),
            );
            const { client } = yield* SampleServer.connect((yield* jobs()).registrations, { state });
            const reopened = yield* client.callTool({ name: 'get_count', arguments: { handle } });
            assert.deepStrictEqual([reopened.isError, SampleServer.lines(reopened)], [false, ['0']]);
        }, Effect.provide(layer)),
    );
});
