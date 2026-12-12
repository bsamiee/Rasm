import { assert, it } from '@effect/vitest';
import { Locale } from '@rasm/format/locale';
import { Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LocaleJson = Schema.toCodecJson(Locale);

// --- [TESTS] ---------------------------------------------------------------------------

it('decodes a BCP 47 tag to its canonical locale and encodes it back', () => {
    const decoded = Schema.decodeSync(LocaleJson)('ar-eg-u-nu-arab');
    assert.instanceOf(decoded, Intl.Locale);
    assert.strictEqual(Schema.encodeSync(LocaleJson)(decoded), 'ar-EG-u-nu-arab');
});

it('rejects an invalid BCP 47 tag', () => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(LocaleJson)('en_US')));
});
