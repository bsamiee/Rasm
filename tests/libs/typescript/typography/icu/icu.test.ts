import { assert, describe, it } from '@effect/vitest';
import { Array } from 'effect';
import { CaseMapper, CodePointSetBuilder, CodePointSetData, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, WordSegmenter } from 'icu';
import { dictionaries } from 'icu/dictionaries';

// --- [FIXTURES] ------------------------------------------------------------------------

const NORMAL = { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.Normal } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('icu', () => {
    it('answers static, instance, and getter predicates with booleans', () => {
        const hexadecimal = CodePointSetData.createAsciiHexDigit();
        assert.deepStrictEqual([CodePointSetData.alphabeticForChar(0x41), hexadecimal.contains(0x46), hexadecimal.contains(0x47), new CodePointSetBuilder().isEmpty], [true, true, false, true]);
    });

    it('iterates every code point of every range in a set', () => {
        assert.strictEqual(String.fromCodePoint(...CodePointSetData.createAsciiHexDigit().iterRanges()), '0123456789ABCDEFabcdef');
    });

    it.for([
        { source: 'static non-complex', segmenter: LineSegmenter.createForNonComplexScripts() },
        { source: 'static dictionary', segmenter: LineSegmenter.createDictionary() },
        { source: 'provided non-complex', segmenter: LineSegmenter.forNonComplexScriptsWithOptionsAndProvider(dictionaries, null, NORMAL) },
        { source: 'provided dictionary', segmenter: LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, Locale.fromString('th'), NORMAL) },
    ])('breaks after a maqaf inside a word alone in $source rules, as LB20a of Unicode 17 does', ({ segmenter }) => {
        assert.deepStrictEqual(
            ['\u{5BE}a', 'a\u{5BE}a'].map((text) => [...segmenter.segment(text)]),
            [
                [0, 2],
                [0, 2, 3],
            ],
        );
    });

    it('passes every letter of a long text into the module', () => {
        assert.strictEqual(CaseMapper.uppercaseWithCompiledData('д'.repeat(300), Locale.fromString('ru')), 'Д'.repeat(300));
    });

    it('holds the Japanese dictionary in the binary', () => {
        assert.deepStrictEqual([...WordSegmenter.createDictionary().segment('東京都渋谷区')], [0, 2, 3, 5, 6]);
    });

    it.for([
        { locale: 'th', words: ['ภาษา', 'ไทย', 'ง่าย', 'นิด', 'เดียว'] },
        { locale: 'my', words: ['မြန်မာဘာသာ', 'စကား'] },
        { locale: 'km', words: ['ភាសាខ្មែរ', 'មាន', 'ប្រវត្តិ', 'យូរលង់'] },
        { locale: 'lo', words: ['ພາສາ', 'ລາວ', 'ເປັນ', 'ພາສາ', 'ປະຈຳ', 'ຊາດ'] },
    ])('finds $locale words and line breaks through the dictionary provider', ({ locale, words }) => {
        const text = words.join('');
        const language = Locale.fromString(locale);
        const offsets = Array.scan(words, 0, (offset, word) => offset + word.length);
        assert.deepStrictEqual([...WordSegmenter.createDictionaryWithContentLocaleAndProvider(dictionaries, language).segment(text)], offsets);
        assert.deepStrictEqual([...LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, language, NORMAL).segment(text)], offsets);
    });
});
