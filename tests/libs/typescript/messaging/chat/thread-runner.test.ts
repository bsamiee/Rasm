import { assert, layer } from '@effect/vitest';
import { ThreadRunner } from '@rasm/chat/thread-runner';
import { Array, DateTime, Deferred, Effect, Fiber, Layer, Ref } from 'effect';
import { ChatThread } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(ThreadRunner, ThreadRunner.make), { buildPerTest: true })('ThreadRunner', (it) => {
    it.effect(
        'serializes work for one logical thread, stamps startedAt at execution, and admits another thread concurrently',
        Effect.fnUntraced(function* () {
            const runner = yield* ThreadRunner;
            const entered = yield* Deferred.make<void>();
            const release = yield* Deferred.make<void>();
            const trace = yield* Ref.make<readonly (readonly [string, number])[]>([]);
            const thread = ChatThread.make('test', 'one');
            const first = yield* runner
                .run(thread, ({ startedAt }) =>
                    Ref.update(trace, Array.append(['first', DateTime.toEpochMillis(startedAt)] as const)).pipe(Effect.andThen(Deferred.succeed(entered, undefined)), Effect.andThen(Deferred.await(release)), Effect.andThen(Ref.update(trace, Array.append(['first finished', DateTime.toEpochMillis(startedAt)] as const)))),
                )
                .pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            assert.isTrue(yield* runner.isRunning(thread));
            const second = yield* runner.run(ChatThread.make('test', 'one'), ({ startedAt }) => Ref.update(trace, Array.append(['second', DateTime.toEpochMillis(startedAt)] as const))).pipe(Effect.forkChild({ startImmediately: true }));
            yield* runner.run(ChatThread.make('test', 'two'), ({ startedAt }) => Ref.update(trace, Array.append(['other', DateTime.toEpochMillis(startedAt)] as const)));
            assert.deepStrictEqual(yield* Ref.get(trace), [
                ['first', 0],
                ['other', 0],
            ]);
            yield* TestClock.adjust('5 seconds');
            yield* Deferred.succeed(release, undefined);
            yield* Fiber.join(first);
            yield* Fiber.join(second);
            assert.deepStrictEqual(yield* Ref.get(trace), [
                ['first', 0],
                ['other', 0],
                ['first finished', 0],
                ['second', 5000],
            ]);
            assert.isFalse(yield* runner.isRunning(thread));
        }),
    );

    it.effect(
        'cancelPrevious releases the preceding turn via its stop signal before starting the next',
        Effect.fnUntraced(function* () {
            const runner = yield* ThreadRunner;
            const thread = ChatThread.make('test', 'turn');
            const entered = yield* Deferred.make<void>();
            const signals = yield* Ref.make<readonly boolean[]>([]);
            const previous = yield* runner
                .run(thread, ({ isStopped, stopSignal }) =>
                    Effect.gen(function* () {
                        yield* Ref.update(signals, Array.append(yield* isStopped));
                        yield* Deferred.succeed(entered, undefined);
                        yield* stopSignal;
                        yield* Ref.update(signals, Array.append(yield* isStopped));
                    }),
                )
                .pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            yield* runner.run(thread, ({ isStopped }) => Effect.flatMap(isStopped, (stopped) => Ref.update(signals, Array.append(stopped))), { cancelPrevious: true });
            yield* Fiber.join(previous);
            assert.deepStrictEqual(yield* Ref.get(signals), [false, true, false]);
            assert.isFalse(yield* runner.stop(thread));
        }),
    );

    it.effect(
        'stop signals an active turn and reports false once no turn is running',
        Effect.fnUntraced(function* () {
            const runner = yield* ThreadRunner;
            const thread = ChatThread.make('test', 'active');
            const entered = yield* Deferred.make<void>();
            const running = yield* runner.run(thread, ({ stopSignal, isStopped }) => Deferred.succeed(entered, undefined).pipe(Effect.andThen(stopSignal), Effect.andThen(isStopped))).pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            assert.isTrue(yield* runner.stop(thread));
            assert.isTrue(yield* Fiber.join(running));
            assert.isFalse(yield* runner.stop(thread));
        }),
    );

    it.effect(
        'cleans running state on work failure and interruption so a subsequent turn runs',
        Effect.fnUntraced(function* () {
            const runner = yield* ThreadRunner;
            const thread = ChatThread.make('test', 'turn');
            assert.strictEqual(yield* Effect.flip(runner.run(thread, () => Effect.fail('refused'))), 'refused');
            assert.isFalse(yield* runner.isRunning(thread));
            const entered = yield* Deferred.make<void>();
            const interrupted = yield* runner.run(thread, () => Deferred.succeed(entered, undefined).pipe(Effect.andThen(Effect.never))).pipe(Effect.forkChild);
            yield* Deferred.await(entered);
            yield* Fiber.interrupt(interrupted);
            assert.isFalse(yield* runner.isRunning(thread));
            assert.strictEqual(yield* runner.run(thread, () => Effect.succeed('next')), 'next');
        }),
    );
});
