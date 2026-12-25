import { Array, Cause, Effect, Queue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectLines = Effect.fnUntraced(function* (subject: string) {
    const lines = yield* Queue.unbounded<string, Cause.Done>();
    const failure = (reason: string, left: readonly string[]) => new Cause.UnknownError(left, [`${subject} ${reason}`, ...left].join('\n'));
    yield* Effect.addFinalizer(() => Effect.flatMap(Queue.collect(lines), Array.match({ onEmpty: () => Effect.void, onNonEmpty: (left) => Effect.die(failure('wrote lines no test expects', left)) })));
    return { lines, failure };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { collectLines };
