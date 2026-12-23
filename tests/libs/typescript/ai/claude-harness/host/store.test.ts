import { describe, expect, it } from '@effect/vitest';
import { makeStore } from '@rasm/claude-harness/host/store';
import { Chunk, Clock, Duration, Effect, Fiber, MutableRef, Number, Option, Schedule, Schema, UndefinedOr } from 'effect';
import { TestClock } from 'effect/testing';
import { FakeEngine } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

describe('Store', () => {
    it.effect('recomputes a conflicting update against the winning write', () =>
        Effect.gen(function* () {
            const attempts = MutableRef.make(Chunk.empty<number>());
            const backing = FakeEngine.store(
                { total: { value: 7, version: 1 } },
                {
                    onSet: (key, _value, condition) =>
                        UndefinedOr.map(condition, ({ ifVersion }) => {
                            MutableRef.update(attempts, Chunk.append(ifVersion));
                            return Chunk.size(attempts.current) === 1 ? backing.put(key, 19) : undefined;
                        }),
                },
            );
            const store = makeStore(FakeEngine.make({ store: backing.noun }));
            const update = yield* Effect.forkChild(store.update('total', Schema.Int, { compute: (current) => Option.map(current, (total) => total + 5), schedule: Schedule.spaced('100 millis') }));
            yield* TestClock.adjust('100 millis');

            expect(yield* Fiber.join(update)).toStrictEqual(Option.some(24));
            expect(yield* store.get('total', Schema.Int)).toStrictEqual(Option.some(24));
            expect(Chunk.toReadonlyArray(attempts.current)).toStrictEqual([1, 2]);
        }),
    );

    it.effect('writes nothing where the change keeps the stored value', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store({ total: { value: 7, version: 1 } });
            const store = makeStore(FakeEngine.make({ store: backing.noun }));

            expect(yield* store.update('total', Schema.Int, () => Option.none())).toStrictEqual(Option.none());
            expect(backing.read('total')).toStrictEqual({ value: 7, version: 1 });
        }),
    );

    it.effect('fails an update that loses every try its schedule allows', () =>
        Effect.gen(function* () {
            const writes = MutableRef.make(0);
            const backing = FakeEngine.store(
                { total: { value: 7, version: 1 } },
                {
                    onSet: (key) => {
                        MutableRef.update(writes, Number.increment);
                        return backing.put(key, 99);
                    },
                },
            );
            const store = makeStore(FakeEngine.make({ store: backing.noun }));
            const conflict = yield* Effect.flip(store.update('total', Schema.Int, { compute: () => Option.some(10), schedule: Schedule.recurs(2) }));

            expect(conflict.reason).toStrictEqual({ _tag: 'Conflict', owner: 'total' });
            expect(MutableRef.get(writes)).toBe(3);
        }),
    );

    it.effect('rejects a stored value outside the caller schema without changing it', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store({ total: { value: 'seven', version: 3 } });
            const store = makeStore(FakeEngine.make({ store: backing.noun }));
            const failure = yield* Effect.flip(store.update('total', Schema.Int, () => Option.some(9)));

            expect(failure.reason._tag).toBe('InvalidReply');
            expect(backing.read('total')).toStrictEqual({ value: 'seven', version: 3 });
        }),
    );

    it.effect('gives a held lock to another owner only once its time is up, and leaves it to a later holder on release', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store();
            const now = yield* Clock.clockWith((clock) => Effect.succeed(clock.currentTimeMillisUnsafe.bind(clock)));
            const store = makeStore(FakeEngine.make({ store: backing.noun, clock: { now: () => Promise.resolve(now()) } }));
            const acquired = yield* Effect.scoped(
                Effect.gen(function* () {
                    expect(yield* store.withLock('lease', { owner: 'first', ttl: Duration.seconds(3) })).toBe(true);

                    yield* TestClock.adjust(Duration.millis(2999));

                    expect(yield* Effect.scoped(store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) }))).toBe(false);

                    yield* TestClock.adjust(Duration.millis(1));

                    expect(yield* store.withLock('lease', { owner: 'second', ttl: Duration.seconds(8) })).toBe(true);

                    return backing.put('lease', { owner: 'third', expiresAtMs: 17_000 });
                }),
            );

            expect(backing.read('lease')).toStrictEqual({ value: { owner: 'third', expiresAtMs: 17_000 }, version: acquired });
        }),
    );

    it.effect('refuses an expired lock another owner takes first, and leaves it to that owner', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store({ lease: { value: { owner: 'expired', expiresAtMs: 50 }, version: 2 } }, { onSet: (key, _value, condition) => (condition?.ifVersion === 2 ? backing.put(key, { owner: 'winner', expiresAtMs: 9000 }) : undefined) });
            const store = makeStore(FakeEngine.make({ store: backing.noun, clock: { now: () => Promise.resolve(100) } }));
            const acquired = yield* Effect.scoped(store.withLock('lease', { owner: 'loser', ttl: Duration.seconds(5) }));

            expect(acquired).toBe(false);
            expect(backing.read('lease').value).toStrictEqual({ owner: 'winner', expiresAtMs: 9000 });
        }),
    );

    it.effect.each([
        { held: { owner: 'gone', expiresAtMs: 20_000 }, isAlive: false, wanted: true },
        { held: { owner: 'present', expiresAtMs: 20_000 }, isAlive: true, wanted: false },
        { held: { damaged: 'lease' }, isAlive: true, wanted: true },
    ])('takes a lock held as $held over: $wanted', ({ held, isAlive, wanted }) =>
        Effect.gen(function* () {
            const backing = FakeEngine.store({ lease: { value: held, version: 2 } });
            const store = makeStore(FakeEngine.make({ store: backing.noun, clock: { now: () => Promise.resolve(100) } }));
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
