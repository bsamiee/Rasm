import { assert, it, vi } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { Array, Option, Schema, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { requested: ['fr', 'fa'], available: ['en', 'fa'], matched: 'fa', rule: 'the first language asked for that is available' },
    { requested: ['zh-TW'], available: ['zh-Hans', 'zh-Hant'], matched: 'zh-Hant', rule: 'the script a region writes in' },
    { requested: ['en-GB'], available: ['en-US', 'en'], matched: 'en', rule: 'a language without region over another region' },
    { requested: ['en'], available: ['en-GB', 'en-US'], matched: 'en-US', rule: 'the region a language is most used in over another' },
    { requested: ['pt-PT'], available: ['en', 'pt-BR'], matched: 'pt-BR', rule: 'another region of the language' },
    { requested: ['sr-Latn', 'en'], available: ['en', 'sr'], matched: 'sr', rule: 'a language in another script before the next language' },
    { requested: ['xx'], available: ['sr', 'en'], matched: undefined, rule: 'nothing for a language not available' },
])('matches $requested against $available as $matched, $rule', ({ requested, available, matched }) => {
    const locales = (tags: readonly string[]) => tags.map((tag) => new Intl.Locale(tag));
    assert.strictEqual(Locale.match(locales(requested), locales(available)).pipe(Option.map(Struct.get('baseName')), Option.getOrUndefined), matched);
});

it('reads the direction of a language, in an engine that states it and in one that does not', () => {
    const rightToLeft = ['ar', 'arc', 'ckb', 'dv', 'fa', 'ff-Adlm', 'he', 'ks', 'nqo', 'pa-PK', 'ps', 'rhg', 'sd', 'syr', 'ug', 'ur', 'uz-AF', 'yi'].map((tag) => new Intl.Locale(tag));
    const leftToRight = ['az', 'en', 'fa-Latn', 'hi', 'ja', 'ku', 'pa', 'sr', 'tr', 'zh-Hant'].map((tag) => new Intl.Locale(tag));
    const readDirections = () => [rightToLeft, leftToRight].map((locales) => Array.dedupe(locales.map(Locale.directionOf)));
    const stated = readDirections();
    vi.stubGlobal('Intl', { Locale: { prototype: {} } });
    const derived = readDirections();
    vi.unstubAllGlobals();
    assert.deepStrictEqual({ stated, derived }, { stated: [['rtl'], ['ltr']], derived: [['rtl'], ['ltr']] });
});

it('starts a week where a region does, and on Monday in an engine that does not state it', () => {
    const locales = ['en-US', 'fa-IR', 'de-DE'].map((tag) => new Intl.Locale(tag));
    const stated = locales.map(Locale.firstDayOf);
    vi.stubGlobal('Intl', { Locale: { prototype: {} } });
    const derived = locales.map(Locale.firstDayOf);
    vi.unstubAllGlobals();
    assert.deepStrictEqual({ stated, derived }, { stated: [7, 6, 1], derived: [1, 1, 1] });
});

it('carries the digits of a locale through JSON, and refuses a malformed tag as an issue', () => {
    const Json = Schema.fromJsonString(Schema.toCodecJson(Locale));
    const decoded = Schema.decodeOption(Json)('"ar-eg-u-nu-arab"');
    assertSome(
        Option.map(decoded, (locale) => new Format({ locales: locale }).number(123)),
        '١٢٣',
    );
    assertSome(Option.map(decoded, Schema.encodeSync(Json)), '"ar-EG-u-nu-arab"');
    assertNone(Schema.decodeOption(Json)('"en_US"'));
});
