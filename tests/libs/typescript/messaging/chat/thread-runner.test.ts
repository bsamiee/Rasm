import { assert, it } from '@effect/vitest';
import { ThreadRunner } from '@rasm/chat/thread-runner';
import { Array, Deferred, Effect, Fiber, Ref } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect(
    'serializes work for one logical thread while admitting another thread concurrently',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner.make;
        const entered = yield* Deferred.make<void>();
        const release = yield* Deferred.make<void>();
        const trace = yield* Ref.make<readonly string[]>([]);
        const thread = ChatThread.make('test', 'one');
        const first = yield* runner.run(thread, () => Ref.update(trace, Array.append('first')).pipe(Effect.andThen(Deferred.succeed(entered, undefined)), Effect.andThen(Deferred.await(release)), Effect.andThen(Ref.update(trace, Array.append('first finished'))))).pipe(Effect.forkChild);
        yield* Deferred.await(entered);
        assert.isTrue(yield* runner.isRunning(thread));
        const second = yield* runner.run(ChatThread.make('test', 'one'), () => Ref.update(trace, Array.append('second'))).pipe(Effect.forkChild({ startImmediately: true }));
        yield* runner.run(ChatThread.make('test', 'two'), () => Ref.update(trace, Array.append('other')));
        assert.deepStrictEqual(yield* Ref.get(trace), ['first', 'other']);
        yield* Deferred.succeed(release, undefined);
        yield* Fiber.join(first);
        yield* Fiber.join(second);
        assert.deepStrictEqual(yield* Ref.get(trace), ['first', 'other', 'first finished', 'second']);
        assert.isFalse(yield* runner.isRunning(thread));
    }),
);

it.effect(
    'cancelPrevious releases the preceding turn via its stop signal before starting the next',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner.make;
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
    'cleans running state on work failure and accepts a new turn',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner.make;
        const thread = ChatThread.make('test', 'turn');
        assert.strictEqual(yield* Effect.flip(runner.run(thread, () => Effect.fail('refused'))), 'refused');
        assert.isFalse(yield* runner.isRunning(thread));
        assert.strictEqual(yield* runner.run(thread, () => Effect.succeed('next')), 'next');
    }),
);
