import { assert, it } from '@effect/vitest';
import { Corpus } from '@rasm/quran/corpus';
import { QuranError } from '@rasm/quran/errors';
import { Effect, ErrorReporter, Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'preserves unreadable mushaf JSON as a warn-level QuranError with its parse cause',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.some('{malformed') })));
        assert.instanceOf(failure, QuranError);
        assert.deepStrictEqual(failure.reason, { _tag: 'Unreadable' });
        assert.strictEqual(failure.subject, 'mushaf JSON');
        assert.instanceOf(failure.cause, SyntaxError);
        assert.strictEqual(failure[ErrorReporter.severity], 'Warn');
        assert.isFalse(failure[ErrorReporter.ignore]);
        assert.deepStrictEqual(failure[ErrorReporter.attributes], { subject: 'mushaf JSON', reason: 'Unreadable' });
    }),
);
