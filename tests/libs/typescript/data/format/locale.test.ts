import { assert, it } from '@effect/vitest';
import { Locale } from '@rasm/format/locale';
import { Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LocaleJson = Schema.toCodecJson(Locale);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { input: 'en', canonical: 'en', locale: new Intl.Locale('en') },
    { input: 'EN-us', canonical: 'en-US', locale: new Intl.Locale('en-US') },
    { input: 'zh-hans-cn', canonical: 'zh-Hans-CN', locale: new Intl.Locale('zh-Hans-CN') },
    { input: 'ar-eg-u-nu-arab', canonical: 'ar-EG-u-nu-arab', locale: new Intl.Locale('ar-EG-u-nu-arab') },
])('decodes and canonicalizes BCP 47 tag $input as $canonical', ({ input, canonical, locale }) => {
    const decoded = Schema.decodeSync(LocaleJson)(input);
    assert.instanceOf(decoded, Intl.Locale);
    assert.strictEqual(decoded.toString(), canonical);
    assert.strictEqual(Schema.encodeSync(LocaleJson)(locale), canonical);
});

it.each(['', '123', 'en--US', 'en_US'])('rejects invalid BCP 47 tag %j', (bad) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(LocaleJson)(bad)));
});
