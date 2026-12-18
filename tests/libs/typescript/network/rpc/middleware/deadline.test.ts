import { assert, describe, it } from '@effect/vitest';
import { RpcError } from '@rasm/rpc/errors';
import { Deadline } from '@rasm/rpc/middleware/deadline';
import { Duration, Effect, Fiber, Layer, Option, Ref, Schema, Stream } from 'effect';
import { Headers } from 'effect/http';
import { Rpc, RpcClient, RpcGroup, RpcMiddleware, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const SlowRpcs = RpcGroup.make(
    Rpc.make('echo', { payload: { value: Schema.String }, success: Schema.String, error: RpcError }),
    Rpc.make('slow', { payload: { delayMs: Schema.Int }, success: Schema.String, error: RpcError }),
    Rpc.make('ticks', { payload: { intervalMs: Schema.Int }, success: Schema.Int, error: RpcError, stream: true }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Deadline, () => {
    it.effect.each([
        { client: Duration.millis(100), server: Duration.seconds(5) },
        { client: Duration.seconds(5), server: Duration.millis(100) },
    ])(
        'enforces the tighter of client $client and server $server deadlines while preserving CurrentHeaders',
        Effect.fnUntraced(function* ({ client: timeout, server }) {
            const seenHeaders = yield* Ref.make<Option.Option<string>>(Option.none());
            const Group = SlowRpcs.middleware(Deadline);
            const handlers = Group.toLayer({
                echo: ({ value }, { headers }) => Ref.set(seenHeaders, Headers.get(headers, 'x-trace')).pipe(Effect.as(value)),
                slow: ({ delayMs }) => Effect.sleep(Duration.millis(delayMs)).pipe(Effect.as('done')),
                ticks: ({ intervalMs }) => Effect.sleep(Duration.millis(intervalMs)).pipe(Effect.as(1), Stream.fromEffectRepeat),
            });
            const client = yield* RpcTest.makeClient(Group).pipe(Effect.provide([handlers, Layer.succeed(Deadline, Deadline.make({ max: server })), RpcMiddleware.layerClient(Deadline, Deadline.client(timeout))]));

            const echoed = yield* RpcClient.withHeaders(client.echo({ value: 'ok' }), { 'x-trace': 'keep-me' });
            assert.strictEqual(echoed, 'ok');
            assert.deepStrictEqual(yield* Ref.get(seenHeaders), Option.some('keep-me'));

            const slowFiber = yield* client.slow({ delayMs: 500 }).pipe(Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const slowError = yield* Fiber.join(slowFiber);

            const streamFiber = yield* client.ticks({ intervalMs: 30 }, { headers: { 'x-trace': 'stream-header' } }).pipe(Stream.runCollect, Effect.flip, Effect.forkChild);
            yield* TestClock.adjust(Duration.millis(150));
            const streamError = yield* Fiber.join(streamFiber);
            const expected = { _tag: 'DeadlineExceeded', duration: Duration.millis(100) };
            assert.deepStrictEqual([slowError.reason, streamError.reason], [expected, expected]);
        }, Effect.scoped),
    );
});
