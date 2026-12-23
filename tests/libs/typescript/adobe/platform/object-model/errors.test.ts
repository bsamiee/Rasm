import { assert, describe, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, ErrorReporter, Option, Queue } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(ObjectModelError, () => {
    it.each([
        { cause: Object.assign(new Error('cannot write'), { number: -54 }), number: Option.some(-54) },
        { cause: { number: '54' }, number: Option.none() },
        { cause: { number: 2.5 }, number: Option.none() },
        { cause: undefined, number: Option.none() },
    ])('reads $number as the host error number of $cause', ({ cause, number }) => {
        assert.deepStrictEqual(ObjectModelError.refused('save')(cause).number, number);
    });

    it.effect.each([
        { error: ObjectModelError.unavailable('application')({ number: -1712 }), reports: [{ severity: 'Warn', attributes: { subject: 'application', reason: 'Unavailable', number: -1712 } }] },
        { error: ObjectModelError.invalid('script')(), reports: [] },
        { error: ObjectModelError.refused('save')(), reports: [] },
        { error: ObjectModelError.from({ _tag: 'Cancelled' }, 'export')(), reports: [] },
        { error: ObjectModelError.thrown('script', Option.some(9))(), reports: [] },
    ])(
        'sends $reports to error reporters when a host answers $error.reason._tag',
        Effect.fnUntraced(function* ({ error, reports }) {
            const received = yield* Queue.unbounded<unknown>();
            const reporter = ErrorReporter.make(({ severity, attributes }) => {
                Queue.offerUnsafe(received, { severity, attributes });
            });
            yield* Effect.fail(error).pipe(Effect.withErrorReporting, Effect.provideService(ErrorReporter.CurrentErrorReporters, new Set([reporter])), Effect.flip);
            assert.deepStrictEqual(yield* Queue.clear(received), reports);
        }),
    );
});
