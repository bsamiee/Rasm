import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Context, Deferred, Effect, Fiber, Layer, Option, Queue, Schema, Stream } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Fixtures } from '#/conformance-server';

// --- [MODELS] --------------------------------------------------------------------------

const Selection = Context.Reference<string>('test/mcp/selection', { defaultValue: () => 'unselected' });
const Counter = Context.Reference<number>('test/mcp/counter', { defaultValue: () => 0 });
class Notice extends Schema.Opaque<Notice>()(Schema.Struct({ value: Schema.String, key: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.String), increment: Schema.optionalKey(Schema.Boolean) })) {}
const Leading = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.String), dropped: Schema.optionalKey(Schema.Int) }));
const TestTools = Toolkit.make(
    Tool.make('select', { parameters: Schema.Struct({ value: Schema.String }), success: Schema.String, dependencies: [Server.Handle] }),
    Tool.make('read_selection', { success: Schema.String, dependencies: [Server.Handle] }),
    Tool.make('read_counter', { success: Schema.Int, dependencies: [Server.Handle] }),
    Tool.make('hold_selection', { parameters: Schema.Struct({ next: Schema.optionalKey(Schema.String) }), success: Schema.String, dependencies: [Server.Handle] }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = Effect.fnUntraced(function* (limit: number) {
    const [events, entered, finish, processed] = yield* Effect.all([Queue.unbounded<Notice>(), Deferred.make<void>(), Deferred.make<void>(), Queue.unbounded<string>()]);
    const tools = Layer.effectDiscard(ToolCall.register(TestTools)).pipe(
        Layer.provide(
            TestTools.toLayer({
                select: ({ value }) => Server.Handle.use(({ set }) => set(Selection, value)).pipe(Effect.as(value)),
                read_selection: () => Server.Handle.use(({ get }) => get(Selection)),
                read_counter: () => Server.Handle.use(({ get }) => get(Counter)),
                hold_selection: ({ next }) => Deferred.succeed(entered, undefined).pipe(Effect.andThen(Deferred.await(finish)), Effect.andThen(Server.Handle.use(({ get, set }) => (next === undefined ? get(Selection) : set(Selection, next).pipe(Effect.as(next)))))),
            }),
        ),
    );
    const { client, server } = yield* Fixtures.connected(tools, { limit });
    yield* server.events({
        stream: Stream.fromQueue(events).pipe(Stream.flatMap((event) => Stream.concat(Stream.succeed(event), Stream.fromEffectDrain(Queue.offer(processed, event.value))))),
        route: ({ value, key, target, increment }, state) =>
            target === undefined || Context.get(state, Selection) === target ? Option.some({ notice: { event: value, ...(key !== undefined && { key }) }, ...(increment === true && { state: Context.add(state, Counter, Context.get(state, Counter) + 1) }) }) : Option.none(),
    });
    return {
        client,
        entered,
        finish,
        emit: (event: Notice) =>
            Queue.offer(events, event).pipe(
                Effect.andThen(Queue.take(processed)),
                Effect.tap((value) => Effect.sync(() => assert.strictEqual(value, event.value))),
            ),
        select: Effect.fnUntraced(function* (value: string) {
            const result = yield* client.callTool({ name: 'select', arguments: { value } });
            const [line, selected] = Fixtures.lines(result);
            assert.deepStrictEqual([result.isError, selected], [false, value]);
            return yield* Effect.fromOption(Fixtures.issued(line));
        }),
        read: (handle: string) => client.callTool({ name: 'read_selection', arguments: { handle } }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('notices delivered through handle results', () => {
    it.effect(
        'isolates selected state and routes a notice only to the selected target, consuming it once',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* fixture(8);
            const alpha = yield* select('alpha');
            const beta = yield* select('beta');
            assert.notStrictEqual(alpha, beta);
            yield* emit({ value: 'alpha updated', target: 'alpha' });
            const targeted = yield* read(alpha);
            const other = yield* read(beta);
            const consumed = yield* read(alpha);
            const [leading, selection] = Fixtures.lines(targeted);
            assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Leading)(leading), { notices: ['alpha updated'] });
            assert.deepStrictEqual([targeted.isError, selection, Fixtures.lines(other), Fixtures.lines(consumed)], [false, 'alpha', ['beta'], ['alpha']]);
        }),
    );

    it.effect(
        'keeps the newest notice for a key and reports dropped oldest entries once when the ring is full',
        Effect.fnUntraced(function* () {
            const { select, emit, read } = yield* fixture(2);
            const handle = yield* select('alpha');
            yield* emit({ value: 'obsolete progress', key: 'progress' });
            yield* emit({ value: 'sample ready' });
            yield* emit({ value: 'latest progress', key: 'progress' });
            yield* emit({ value: 'completed' });
            const [leading, selection] = Fixtures.lines(yield* read(handle));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ dropped: 1, notices: ['latest progress', 'completed'] }, 'alpha']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'holds notices while two calls use the handle and delivers them after the other call completes',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* fixture(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'held notice' });
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
            yield* Deferred.succeed(finish, undefined);
            const [leading, selection] = Fixtures.lines(yield* Fiber.join(running));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['held notice'] }, 'alpha']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['alpha']);
        }),
    );

    it.effect(
        'defers event state routing during an in-progress call so queued state updates compose without clobbering handle updates',
        Effect.fnUntraced(function* () {
            const { client, select, emit, read, entered, finish } = yield* fixture(8);
            const handle = yield* select('alpha');
            const running = yield* Effect.forkChild(client.callTool({ name: 'hold_selection', arguments: { handle, next: 'beta' } }));
            yield* Deferred.await(entered);
            yield* emit({ value: 'first state update', increment: true });
            yield* emit({ value: 'post-update target', target: 'beta', increment: true });
            yield* Deferred.succeed(finish, undefined);
            const [leading, selection] = Fixtures.lines(yield* Fiber.join(running));
            assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Leading)(leading), selection], [{ notices: ['first state update', 'post-update target'] }, 'beta']);
            assert.deepStrictEqual(Fixtures.lines(yield* read(handle)), ['beta']);
            assert.deepStrictEqual(Fixtures.lines(yield* client.callTool({ name: 'read_counter', arguments: { handle } })), ['2']);
        }),
    );
});
