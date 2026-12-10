import { Locale } from '@rasm/format/locale';
import { assert, it } from '@effect/vitest';
import { Effect, Result, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LocaleJson = Schema.toCodecJson(Locale);
const ValidTag = Schema.Literals(['en', 'en-US', 'fa-IR', 'ar-EG-u-nu-arab', 'zh-Hans-CN', 'sr-Cyrl-RS', 'de-AT-u-co-phonebk']);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { input: 'en-US', canonical: 'en-US', language: 'en', region: 'US' },
    { input: 'EN-us', canonical: 'en-US', language: 'en', region: 'US' },
    { input: 'zh-hans-cn', canonical: 'zh-Hans-CN', language: 'zh', region: 'CN' },
    { input: 'ar-eg-u-nu-arab', canonical: 'ar-EG-u-nu-arab', language: 'ar', region: 'EG' },
])('decodes and canonicalizes BCP 47 tag $input as $canonical', ({ input, canonical, language, region }) => {
    const decoded = Schema.decodeSync(LocaleJson)(input);
    assert.instanceOf(decoded, Intl.Locale);
    assert.strictEqual(decoded.language, language);
    assert.strictEqual(decoded.region, region);
    assert.strictEqual(Schema.encodeSync(LocaleJson)(decoded), canonical);
});

it.each(['', '123', 'a', 'en--US', 'en-US-', 'en_US'])('rejects invalid BCP 47 tag %j', (bad) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(LocaleJson)(bad)));
});

it.effect(
    'validates Intl.Locale instances and rejects raw strings on Locale schema',
    Effect.fnUntraced(function* () {
        const asserts = new TestSchema.Asserts(Locale);
        const en = new Intl.Locale('en-US');
        assert.isTrue(Schema.is(Locale)(en));
        assert.isFalse(Schema.is(Locale)('en-US'));
        yield* asserts.decoding().succeedEffect(en);
        yield* asserts.decoding().failEffect('en-US', 'Expected Locale');
    }),
);

it.prop(
    'round-trips canonical BCP 47 tags through LocaleJson',
    { tag: ValidTag },
    ({ tag }) => {
        const decoded = Schema.decodeSync(LocaleJson)(tag);
        assert.strictEqual(Schema.encodeSync(LocaleJson)(decoded), tag);
    },
    { arbitrary: { seed: 42 } },
);
