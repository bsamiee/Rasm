import { describe, expect, it } from '@effect/vitest';
import { makeStore } from '@rasm/claude-harness/host/store';
import type { StoreCondition, StoreSetResult } from 'claude-code';
import { Chunk, Clock, Duration, Effect, Fiber, MutableRef, Option, Schedule, Schema, UndefinedOr } from 'effect';
import { TestClock } from 'effect/testing';
import { HarnessFixture } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

describe('Store', () => {
    it.effect('recomputes a conflicting update against the winning write', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ total: { value: 7, version: 1 } });
            const original = backing.noun.set;
            const attempts = MutableRef.make(Chunk.empty<number>());
            const competing = new Map([[1, (key: string) => backing.put(key, 19)]]);
            function set(key: string, value: unknown): Promise<void>;
            function set(key: string, value: unknown, options: StoreCondition): Promise<StoreSetResult>;
            function set(key: string, value: unknown, options?: StoreCondition): Promise<void | StoreSetResult> {
                return UndefinedOr.match(options, {
                    onUndefined: () => original(key, value),
                    onDefined: (condition) => {
                        MutableRef.update(attempts, Chunk.append(condition.ifVersion));
                        competing.get(Chunk.size(attempts.current))?.(key);
                        return original(key, value, condition);
                    },
                });
            }
            const store = makeStore(HarnessFixture.host({ store: { ...backing.noun, set } }));
            const update = yield* Effect.forkChild(store.update('total', Schema.Int, { compute: (current) => Option.map(current, (total) => total + 5), schedule: Schedule.spaced('100 millis') }));
            yield* TestClock.adjust('100 millis');

            expect(yield* Fiber.join(update)).toStrictEqual(Option.some(24));
            expect(yield* store.get('total', Schema.Int)).toStrictEqual(Option.some(24));
            expect(Chunk.toReadonlyArray(attempts.current)).toStrictEqual([1, 2]);
        }),
    );

    it.effect('rejects a stored value outside the caller schema without changing it', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ total: { value: 'seven', version: 3 } });
            const store = makeStore(HarnessFixture.host({ store: backing.noun }));
            const failure = yield* Effect.flip(store.update('total', Schema.Int, () => Option.some(9)));

            expect(failure.reason._tag).toBe('InvalidReply');
            expect(backing.read('total')).toStrictEqual({ value: 'seven', version: 3 });
        }),
    );

    it.effect('expires a held lock at its TTL and preserves the replacement during the original release', () =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store();
            const now = yield* Clock.clockWith((clock) => Effect.succeed(clock.currentTimeMillisUnsafe.bind(clock)));
            const store = makeStore(HarnessFixture.host({ store: backing.noun, clock: { now: () => Promise.resolve(now()) } }));
            const acquired = yield* Effect.scoped(
                Effect.gen(function* () {
                    expect(yield* store.withLock('lease', { owner: 'first', ttl: Duration.seconds(3) })).toBe(true);
                    expect(yield* Effect.scoped(store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) }))).toBe(false);

                    yield* TestClock.adjust('3 seconds');

                    expect(yield* store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) })).toBe(true);

                    const replacement = backing.put('lease', { owner: 'third', expiresAtMs: 17_000 });
                    return replacement;
                }),
            );

            expect(backing.read('lease')).toStrictEqual({ value: { owner: 'third', expiresAtMs: 17_000 }, version: acquired });
        }),
    );

    it.effect.each([
        { held: { owner: 'gone', expiresAtMs: 20_000 }, isAlive: false, wanted: true },
        { held: { owner: 'present', expiresAtMs: 20_000 }, isAlive: true, wanted: false },
        { held: { damaged: 'lease' }, isAlive: true, wanted: true },
    ])('reclaims only dead or malformed leases: $held', ({ held, isAlive, wanted }) =>
        Effect.gen(function* () {
            const backing = HarnessFixture.store({ lease: { value: held, version: 2 } });
            const store = makeStore(HarnessFixture.host({ store: backing.noun, clock: { now: () => Promise.resolve(100) } }));
            const acquired = yield* Effect.scoped(
                Effect.gen(function* () {
                    const got = yield* store.withLock('lease', { owner: 'next', ttl: Duration.seconds(5), isAlive: () => Effect.succeed(isAlive) });

                    expect(backing.read('lease').value).toStrictEqual(wanted ? { owner: 'next', expiresAtMs: 5100 } : held);

                    return got;
                }),
            );

            expect(acquired).toBe(wanted);
            expect(backing.read('lease').value).toStrictEqual(wanted ? undefined : held);
        }),
    );
});
