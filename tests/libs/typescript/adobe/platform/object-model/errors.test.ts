import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, ErrorReporter, Option, Queue } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(ObjectModelError, () => {
    it.each([
        { cause: Object.assign(new Error('cannot write'), { number: -54 }), number: Option.some(-54) },
        { cause: { number: '54' }, number: Option.none() },
        { cause: undefined, number: Option.none() },
    ])('reads $number as the host error number of $cause', ({ cause, number }) => {
        assert.deepStrictEqual(ObjectModelError.refused('save')(cause).number, number);
    });

    it.effect(
        'hands the host error number to error reporters',
        Effect.fnUntraced(function* () {
            const received = yield* Queue.unbounded<unknown>();
            const reporter = ErrorReporter.make(({ severity, attributes }) => {
                Queue.offerUnsafe(received, { severity, attributes });
            });
            yield* Effect.fail(ObjectModelError.unavailable('application')({ number: -1712 })).pipe(Effect.withErrorReporting, Effect.provideService(ErrorReporter.CurrentErrorReporters, new Set([reporter])), Effect.flip);
            assert.deepStrictEqual(yield* Queue.clear(received), [{ severity: 'Warn', attributes: { subject: 'application', reason: 'Unavailable', number: -1712 } }]);
        }),
    );
});
