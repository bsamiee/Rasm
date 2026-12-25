import { assert, layer } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ThreadRunner } from '@rasm/chat/thread-runner';
import { Array, Deferred, Effect, Fiber, Ref } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [FIXTURES] ------------------------------------------------------------------------

const thread = ChatThread.make('test', 'one');

const start = Effect.fnUntraced(function* (work: (turn: { readonly stopSignal: Effect.Effect<void> }) => Effect.Effect<void>, after: Effect.Effect<void>) {
    const turnStart = yield* Deferred.make<void>();
    const running = yield* ThreadRunner.use(({ run }) => run(thread, (turn) => Deferred.succeed(turnStart, undefined).pipe(Effect.andThen(work(turn)), Effect.andThen(after)))).pipe(Effect.forkChild);
    yield* Deferred.await(turnStart);
    return running;
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(ThreadRunner.layer, { buildPerTest: true })('ThreadRunner', (methods) => {
    methods.effect(
        'runs the turns of one thread in turn, and those of another beside them',
        Effect.fnUntraced(function* () {
            const { run, stop, isRunning } = yield* ThreadRunner;
            const trace = yield* Ref.make(Array.empty<string>());
            const mark = (step: string) => Ref.update(trace, Array.append(step));
            const first = yield* start(({ stopSignal }) => stopSignal, mark('first'));
            const second = yield* run(ChatThread.make('test', 'one'), () => mark('second')).pipe(Effect.forkChild({ startImmediately: true }));
            yield* run(ChatThread.make('test', 'two'), () => mark('other'));
            assert.deepStrictEqual([yield* isRunning(thread), yield* stop(thread)], [true, true]);
            yield* Fiber.joinAll([first, second]);
            assert.deepStrictEqual(yield* Ref.get(trace), ['other', 'first', 'second']);
            assert.deepStrictEqual([yield* isRunning(thread), yield* stop(thread)], [false, false]);
        }),
    );

    methods.effect(
        'stopPrevious stops the running turn and starts none of those waiting before it',
        Effect.fnUntraced(function* () {
            const { run } = yield* ThreadRunner;
            yield* start(({ stopSignal }) => stopSignal, Effect.void);
            const waiting = yield* run(thread, () => Effect.die('superseded turn started')).pipe(Effect.forkChild({ startImmediately: true }));
            assertSome(yield* run(thread, ({ isStopped }) => isStopped, { stopPrevious: true }), false);
            assertNone(yield* Fiber.join(waiting));
        }),
    );

    methods.effect(
        'frees a thread whose turn failed or was interrupted',
        Effect.fnUntraced(function* () {
            const { run, isRunning } = yield* ThreadRunner;
            assert.strictEqual(yield* Effect.flip(run(thread, () => Effect.fail('refused'))), 'refused');
            yield* Effect.flatMap(
                start(() => Effect.never, Effect.void),
                Fiber.interrupt,
            );
            assert.isFalse(yield* isRunning(thread));
            assertSome(yield* run(thread, () => Effect.succeed('next')), 'next');
        }),
    );
});
