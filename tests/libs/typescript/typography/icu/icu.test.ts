import { assert, describe, it } from '@effect/vitest';
import { dictionaries } from '@rasm/icu/dictionaries';
import { CaseMapper, CodePointSetBuilder, CodePointSetData, type LineBreakOptions_obj, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, WordSegmenter } from '@rasm/icu/icu4x';
import { Array } from 'effect';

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
        { source: 'static automatic', segmenter: LineSegmenter.createAuto() },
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

    it.for([
        { rules: 'static non-complex', open: (options: LineBreakOptions_obj) => LineSegmenter.forNonComplexScriptsWithOptions(null, options) },
        { rules: 'static dictionary', open: (options: LineBreakOptions_obj) => LineSegmenter.dictionaryWithOptions(null, options) },
        { rules: 'static automatic', open: (options: LineBreakOptions_obj) => LineSegmenter.autoWithOptions(null, options) },
        { rules: 'provided non-complex', open: (options: LineBreakOptions_obj) => LineSegmenter.forNonComplexScriptsWithOptionsAndProvider(dictionaries, null, options) },
        { rules: 'provided dictionary', open: (options: LineBreakOptions_obj) => LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, null, options) },
        { rules: 'provided automatic', open: (options: LineBreakOptions_obj) => LineSegmenter.autoWithOptionsAndProvider(dictionaries, null, options) },
    ])('breaks lines of $rules rules by the options it is given', ({ open }) => {
        const breaks = (text: string, options: LineBreakOptions_obj) => [...open({ ...NORMAL, ...options }).segment(text)];
        assert.deepStrictEqual(
            [breaks('東京 京都', {}), breaks('東京 京都', { wordOption: LineBreakWordOption.KeepAll }), breaks('あっ', { strictness: LineBreakStrictness.Strict }), breaks('あっ', { strictness: LineBreakStrictness.Loose })],
            [
                [0, 1, 3, 4, 5],
                [0, 3, 5],
                [0, 2],
                [0, 1, 2],
            ],
        );
    });

    it('passes every letter of a long text into the module', () => {
        assert.strictEqual(CaseMapper.uppercaseWithCompiledData('д'.repeat(300), Locale.fromString('ru')), 'Д'.repeat(300));
    });

    it('finds Japanese and Thai words of one text by its own dictionary and the provided ones', () => {
        const segmenter = WordSegmenter.createAutoWithContentLocaleAndProvider(dictionaries, Locale.unknown());
        assert.deepStrictEqual(
            [WordSegmenter.createAuto().segment('東京都渋谷区'), segmenter.segment('東京都渋谷区ภาษาไทย')].map((offsets) => [...offsets]),
            [
                [0, 2, 3, 5, 6],
                [0, 2, 3, 5, 6, 10, 13],
            ],
        );
    });

    it('names the argument of a wrong class', () => {
        assert.throws(() => {
            Reflect.apply(LineSegmenter.autoWithOptions, LineSegmenter, ['th', NORMAL]);
        }, 'contentLocale is not a Locale');
    });

    it.for([
        { locale: 'th', words: ['ภาษา', 'ไทย', 'ง่าย', 'นิด', 'เดียว'] },
        { locale: 'my', words: ['မြန်မာဘာသာ', 'စကား'] },
        { locale: 'km', words: ['ភាសាខ្មែរ', 'មាន', 'ប្រវត្តិ', 'យូរលង់'] },
        { locale: 'lo', words: ['ພາສາ', 'ລາວ', 'ເປັນ', 'ພາສາ', 'ປະຈຳ', 'ຊາດ'] },
    ])('finds $locale words and line breaks through the dictionary provider, by name and by itself', ({ locale, words }) => {
        const text = words.join('');
        const language = Locale.fromString(locale);
        const offsets = Array.scan(words, 0, (offset, word) => offset + word.length);
        assert.deepStrictEqual(
            [
                WordSegmenter.createDictionaryWithContentLocaleAndProvider(dictionaries, language),
                WordSegmenter.createAutoWithContentLocaleAndProvider(dictionaries, language),
                LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, language, NORMAL),
                LineSegmenter.autoWithOptionsAndProvider(dictionaries, language, NORMAL),
            ].map((segmenter) => [...segmenter.segment(text)]),
            Array.replicate(offsets, 4),
        );
    });
});
