import { assert, it } from '@effect/vitest';
import { Corpus } from '@rasm/quran/corpus';
import { QuranError } from '@rasm/quran/errors';
import { Effect, ErrorReporter, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';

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

it.effect(
    'rejects unpinned text against the published annotation digest and exposes both editions in reporting attributes',
    Effect.fnUntraced(function* () {
        const corpus = yield* Schema.decodeEffect(Corpus)({
            surahs: [{ number: 1, names: ['Synthetic'], ayahs: [{ number: 1, text: 'A😀ب𞸀C' }] }],
            pages: [],
        });
        const failure = yield* Effect.flip(corpus.tajweed([1, 1]));
        assert.instanceOf(failure, QuranError);
        assert.deepStrictEqual(failure.reason, {
            _tag: 'Mismatched',
            expected: 'b5d29736bb3ef49d9d331c4e60a59d83fe899b921e9e8dc35911bd4a18ce55f3',
            actual: '9b7eb48c406cd0def41b41a3cf1919343c274a8d25f6ab62b06bc6b4a9737103',
        });
        assert.strictEqual(failure.subject, 'tajweed edition sha256');
        assert.strictEqual(failure[ErrorReporter.severity], 'Info');
        assert.isTrue(failure[ErrorReporter.ignore]);
        assert.deepStrictEqual(failure[ErrorReporter.attributes], {
            reason: 'Mismatched',
            subject: 'tajweed edition sha256',
            expected: 'b5d29736bb3ef49d9d331c4e60a59d83fe899b921e9e8dc35911bd4a18ce55f3',
            actual: '9b7eb48c406cd0def41b41a3cf1919343c274a8d25f6ab62b06bc6b4a9737103',
        });
    }, Effect.provide(Digest.layerWebCrypto)),
);
