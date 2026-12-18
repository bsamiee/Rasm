import { assert, describe, it } from '@effect/vitest';
import { withCircuitBreaker } from '@rasm/rpc/circuit-breaker';
import { RpcError } from '@rasm/rpc/errors';
import { Duration, Effect, Layer, Number, Ref, Schema, Stream } from 'effect';
import { CircuitBreaker } from 'effect/persistence';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const UnavailableRpcs = RpcGroup.make(Rpc.make('failUnavailable', { success: Schema.String, error: RpcError }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(withCircuitBreaker, () => {
    it.effect(
        'trips withCircuitBreaker on RpcError(Unavailable) and opens circuit with retryAfter',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const handlers = UnavailableRpcs.toLayer({
                failUnavailable: () => Ref.update(calls, Number.increment).pipe(Effect.andThen(RpcError.of({ _tag: 'Unavailable', detail: 'backend down', retryAfter: Duration.seconds(2) }, 'failUnavailable'))),
            });
            const raw = yield* RpcTest.makeClient(UnavailableRpcs).pipe(Effect.provide(handlers));
            const breakerLayer = CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(2), openDuration: Duration.seconds(5) }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory()));
            const client = yield* withCircuitBreaker(UnavailableRpcs, raw).pipe(Effect.provide(breakerLayer));

            yield* Effect.flip(client.failUnavailable());
            yield* Effect.flip(client.failUnavailable());
            const rejected = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(rejected, RpcError);
            assert.strictEqual(rejected.reason._tag, 'Unavailable');
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(rejected.reason) && rejected.reason.retryAfter, Duration.seconds(5));
            assert.strictEqual(yield* Ref.get(calls), 2);
            yield* TestClock.adjust('2 seconds');
            const stillOpen = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(stillOpen, RpcError);
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(stillOpen.reason) && stillOpen.reason.retryAfter, Duration.seconds(3));
            assert.strictEqual(yield* Ref.get(calls), 2);
            yield* TestClock.adjust('3 seconds');
            const probe = yield* Effect.flip(client.failUnavailable());
            assert.instanceOf(probe, RpcError);
            assert.deepStrictEqual(probe.reason, { _tag: 'Unavailable', detail: 'backend down', retryAfter: Duration.seconds(2) });
            assert.strictEqual(yield* Ref.get(calls), 3);
        }, Effect.scoped),
    );

    it.effect(
        'counts a streaming failure before its first element and allows a successful probe to reopen the stream',
        Effect.fnUntraced(function* () {
            const failures = yield* Ref.make(0);
            const Group = RpcGroup.make(Rpc.make('numbers', { success: Schema.Int, error: RpcError, stream: true }));
            const handlers = Group.toLayer({
                numbers: () =>
                    Ref.updateAndGet(failures, Number.increment).pipe(
                        Effect.map((attempt) => (attempt === 1 ? Stream.fail(RpcError.of({ _tag: 'Unavailable', detail: 'backend down' }, 'numbers')) : Stream.make(2, 5))),
                        Stream.unwrap,
                    ),
            });
            const raw = yield* RpcTest.makeClient(Group).pipe(Effect.provide(handlers));
            const layer = CircuitBreaker.layer({ tripPolicy: CircuitBreaker.consecutive(1), openDuration: '5 seconds' }).pipe(Layer.provide(CircuitBreaker.layerStoreMemory()));
            const client = yield* withCircuitBreaker(Group, raw).pipe(Effect.provide(layer));
            const read = client.numbers().pipe(Stream.runCollect);
            const failed = yield* Effect.flip(read);
            assert.instanceOf(failed, RpcError);
            assert.deepStrictEqual(failed.reason, { _tag: 'Unavailable', detail: 'backend down' });
            const opened = yield* Effect.flip(read);
            assert.instanceOf(opened, RpcError);
            assert.deepStrictEqual(RpcError.fields.reason.guards.Unavailable(opened.reason) && opened.reason.retryAfter, Duration.seconds(5));
            assert.strictEqual(yield* Ref.get(failures), 1);
            yield* TestClock.adjust('5 seconds');
            assert.deepStrictEqual(yield* read, [2, 5]);
            assert.deepStrictEqual(yield* read, [2, 5]);
            assert.strictEqual(yield* Ref.get(failures), 3);
        }),
    );
});
