import { assert, it } from '@effect/vitest';
import { Locale } from '@rasm/format/locale';
import { Option, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { wanted: ['fr', 'fa'], held: ['en', 'fa'], matched: 'fa', rule: 'the first language asked for that is held' },
    { wanted: ['zh-TW'], held: ['zh-Hans', 'zh-Hant'], matched: 'zh-Hant', rule: 'the script a region writes in' },
    { wanted: ['en-GB'], held: ['en-US', 'en'], matched: 'en', rule: 'a language without region over another region' },
    { wanted: ['en'], held: ['en-GB', 'en-US'], matched: 'en-US', rule: 'the region a language is most used in over another' },
    { wanted: ['pt-PT'], held: ['en', 'pt-BR'], matched: 'pt-BR', rule: 'another region of the language' },
    { wanted: ['sr-Latn', 'en'], held: ['en', 'sr'], matched: 'sr', rule: 'a language in another script before the next language' },
    { wanted: ['xx'], held: ['sr', 'en'], matched: undefined, rule: 'nothing for a language not held' },
])('matches $wanted against $held as $matched, $rule', ({ wanted, held, matched }) => {
    const locales = (tags: readonly string[]) => tags.map((tag) => new Intl.Locale(tag));
    assert.strictEqual(Locale.match(locales(wanted), locales(held)).pipe(Option.map(Struct.get('baseName')), Option.getOrUndefined), matched);
});
