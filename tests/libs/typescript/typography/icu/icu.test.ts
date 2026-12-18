import { assert, describe, it } from '@effect/vitest';
import { Array } from 'effect';
import { CaseMapper, CodePointSetBuilder, CodePointSetData, GraphemeClusterSegmenter, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, SentenceSegmenter, WordSegmenter } from 'icu';
import { dictionaries } from 'icu/dictionaries';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NORMAL = { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.Normal } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('icu', () => {
    it('answers static, instance, and getter predicates with booleans', () => {
        const hexadecimal = CodePointSetData.createAsciiHexDigit();
        const emptiness = [[], [0x41]].map((points) => {
            const builder = new CodePointSetBuilder();
            points.forEach((point) => {
                builder.addChar(point);
            });
            return builder.isEmpty;
        });
        assert.deepStrictEqual(
            [0x41, 0x30].map((point) => CodePointSetData.alphabeticForChar(point)),
            [true, false],
        );
        assert.deepStrictEqual(
            [0x46, 0x47].map((point) => hexadecimal.contains(point)),
            [true, false],
        );
        assert.deepStrictEqual(emptiness, [true, false]);
    });

    it('iterates every code point of every range in a set', () => {
        assert.deepStrictEqual([...CodePointSetData.createAsciiHexDigit().iterRanges()], [...Array.range(0x30, 0x39), ...Array.range(0x41, 0x46), ...Array.range(0x61, 0x66)]);
    });

    it.for([
        { kind: 'line', segmenter: LineSegmenter.createAuto(), text: 'hello world', expected: [0, 6, 11] },
        { kind: 'word', segmenter: WordSegmenter.createAuto(), text: 'hello, world!', expected: [0, 5, 6, 7, 12, 13] },
        { kind: 'grapheme cluster', segmenter: new GraphemeClusterSegmenter(), text: 'a\u{301}\u{1F468}\u{200D}\u{1F469}', expected: [0, 2, 7] },
        { kind: 'sentence', segmenter: new SentenceSegmenter(), text: 'First. Second!', expected: [0, 7, 14] },
    ])('iterates $kind boundaries as UTF-16 offsets', ({ segmenter, text, expected }) => {
        assert.deepStrictEqual([...segmenter.segment(text)], expected);
    });

    it.for([
        { block: 'Greek and Coptic', last: '\u{3FF}' },
        { block: 'Cyrillic', last: '\u{400}' },
        { block: 'Hebrew', last: '\u{5D0}' },
        { block: 'Arabic', last: '\u{645}' },
        { block: 'NKo', last: '\u{7FF}' },
        { block: 'Samaritan', last: '\u{800}' },
    ])('uppercases a sentence ending in a $block character through its last character', ({ last }) => {
        const text = `the revised drawings show the east elevation of the archive ${last}`;
        assert.strictEqual(CaseMapper.uppercaseWithCompiledData(text, Locale.fromString('und')), text.toUpperCase());
    });

    it.for([
        { source: 'non-complex', segmenter: LineSegmenter.createForNonComplexScripts() },
        { source: 'automatic', segmenter: LineSegmenter.createAuto() },
        { source: 'dictionary', segmenter: LineSegmenter.createDictionary() },
        { source: 'provided non-complex', segmenter: LineSegmenter.forNonComplexScriptsWithOptionsAndProvider(dictionaries, null, NORMAL) },
        { source: 'provided dictionary', segmenter: LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, Locale.fromString('th'), NORMAL) },
    ])('applies LB20a and LB21a of Unicode 17 from $source rules', ({ segmenter }) => {
        assert.deepStrictEqual(
            ['\u{5BE}a', '\u{58A}a', '\u{5D0}\u{5BE}a'].map((text) => [...segmenter.segment(text)]),
            [
                [0, 2],
                [0, 2],
                [0, 3],
            ],
        );
    });

    it.for([
        { option: 'normal', options: NORMAL, text: '東京 京都', expected: [0, 1, 3, 4, 5] },
        { option: 'keep-all', options: { ...NORMAL, wordOption: LineBreakWordOption.KeepAll }, text: '東京 京都', expected: [0, 3, 5] },
        { option: 'strict', options: { ...NORMAL, strictness: LineBreakStrictness.Strict }, text: 'あっ', expected: [0, 2] },
        { option: 'loose', options: { ...NORMAL, strictness: LineBreakStrictness.Loose }, text: 'あっ', expected: [0, 1, 2] },
    ])('breaks lines by the $option option', ({ options, text, expected }) => {
        assert.deepStrictEqual([...LineSegmenter.forNonComplexScriptsWithOptions(null, options).segment(text)], expected);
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
