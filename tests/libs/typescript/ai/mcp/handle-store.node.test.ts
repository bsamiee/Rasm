import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Context, Deferred, Effect, Fiber, FileSystem, Layer, Option, Queue, Schema, Stream, Struct } from 'effect';
import { McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { Fixtures } from '#/conformance-server';

// --- [MODELS] --------------------------------------------------------------------------

const Call = Schema.Struct({ call: Schema.Int, tool: Schema.String });
const Early = Schema.fromJsonString(Schema.Struct({ early: Schema.Struct({ ...Call.fields, ended: Schema.Json }), pending: Schema.Array(Call).pipe(Schema.optionalKey) }));
const Finished = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ finished: Schema.Struct({ ...Call.fields, isError: Schema.optionalKey(Schema.Boolean), text: Schema.Array(Schema.String).pipe(Schema.optionalKey), interrupted: Schema.optionalKey(Schema.Boolean) }) })) }));
const Count = Context.Reference<number>('test/mcp/count', { defaultValue: () => 0 });
const Jobs = Toolkit.make(
    Tool.make('work', { success: Schema.String }),
    Tool.make('set_count', { parameters: Schema.Struct({ count: Schema.Int }), success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('get_count', { success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('ask_input', { success: Schema.String, failure: Schema.ErrorInstance(), dependencies: [McpSchema.McpRequestContext] }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                set_count: ({ count }) => Server.Handle.use(({ set }) => set(Count, count)).pipe(Effect.as(count)),
                get_count: () => Server.Handle.use(({ get }) => get(Count)),
                ask_input: () => Effect.flatMap(McpSchema.McpRequestContext, ({ requestState }) => (requestState === undefined ? ToolCall.use(({ input }) => input(McpSchema.InputRequired.make({ requestState: 'draft approved' }))) : Effect.succeed(requestState))),
            }),
        ),
        Layer.merge(Layer.effectDiscard(Server.use(({ persist }) => persist('count', Count, Schema.Int)))),
    );
    return { registrations, ended, started };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('persistent handles', () => {
    it.live(
        'restores a handle value and the sealed request state after reopening the same persisted server',
        Effect.fnUntraced(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const reopened = Effect.flatMap(jobs(), (job) => Fixtures.connectedOver(McpProtocol.v2026_07_28)(job.registrations, { state }));
            const created = yield* Effect.scoped(
                Effect.gen(function* () {
                    const { client } = yield* reopened;
                    const count = yield* client.callTool({ name: 'set_count', arguments: { count: 17 } });
                    const [line, value] = Fixtures.lines(count);
                    const handle = yield* Effect.fromOption(Fixtures.issued(line));
                    const asked = yield* Effect.flip(client.callTool({ name: 'ask_input', arguments: { handle } }));
                    const sealed = yield* Option.liftPredicate(asked, Schema.is(McpSchema.InputRequired)).pipe(Option.flatMapNullishOr(Struct.get('requestState')), Effect.fromOption);
                    assert.deepStrictEqual([count.isError, value], [false, '17']);
                    return { handle, sealed };
                }),
            );
            const { client } = yield* reopened;
            const restored = yield* client.callTool({ name: 'get_count', arguments: { handle: created.handle } });
            const resumed = yield* client.callTool({ name: 'ask_input', arguments: {}, requestState: created.sealed });
            assert.deepStrictEqual([restored.isError, Fixtures.lines(restored), resumed.isError, Fixtures.lines(resumed)], [false, ['17'], false, ['draft approved']]);
        }, Effect.provide(layer)),
    );

    it.live(
        'restores the interrupted detached call notice and consumes it once after shutdown and restart',
        Effect.fnUntraced(function* () {
            const state = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const handle = yield* Effect.scoped(
                Effect.gen(function* () {
                    const job = yield* jobs();
                    const { client } = yield* Fixtures.connected(job.registrations, { state });
                    const started = yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(yield* client.callTool({ name: 'set_count', arguments: { count: 41 } }))[0]));
                    const detached = yield* Effect.forkChild(client.callTool({ name: 'work', arguments: { handle: started } }));
                    yield* job.started.pipe(Deferred.await, Effect.raceFirst(Fiber.join(detached)));
                    yield* Queue.offer(job.ended, 'shutdown pending');
                    assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Early)(Fixtures.lines(yield* Fiber.join(detached))[0]), { early: { call: 2, tool: 'work', ended: 'shutdown pending' } });
                    return started;
                }),
            );
            const { client } = yield* Fixtures.connected((yield* jobs()).registrations, { state });
            const [line, count] = Fixtures.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } }));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Finished)(line), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '41']);
            assert.deepStrictEqual(Fixtures.lines(yield* client.callTool({ name: 'get_count', arguments: { handle } })), ['41']);
        }, Effect.provide(layer)),
    );
});
