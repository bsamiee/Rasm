import { assert, it } from '@effect/vitest';
import { Locale } from '@rasm/format/locale';
import { Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Tag = Schema.toCodecJson(Locale);

// --- [TESTS] ---------------------------------------------------------------------------

it('decodes a BCP 47 tag whose canonical form it encodes', () => {
    const locale = Schema.decodeSync(Tag)('ar-eg-u-nu-arab');
    assert.strictEqual(locale.numberingSystem, 'arab');
    assert.strictEqual(Schema.encodeSync(Tag)(locale), 'ar-EG-u-nu-arab');
});

it('refuses the underscore of a POSIX locale name', () => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(Tag)('en_US')));
});
