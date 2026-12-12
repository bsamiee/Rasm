import { assert, describe, it } from '@effect/vitest';
import { Array, Schema } from 'effect';
import { Bidi, CodePointSetData, GraphemeClusterSegmenter, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, WordSegmenter } from 'icu';
import { dictionaries } from 'icu/dictionaries';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/icu boolean coercion and JS iterators', () => {
    it('coerces C bool WASM returns to strict JavaScript booleans rather than 0 or 1', () => {
        const asciiHex = CodePointSetData.createAsciiHexDigit();
        const checks = [
            { actual: CodePointSetData.alphabeticForChar(0x41), expected: true },
            { actual: CodePointSetData.alphabeticForChar(0x30), expected: false },
            { actual: asciiHex.contains(0x46), expected: true },
            { actual: asciiHex.contains(0x47), expected: false },
            { actual: CodePointSetData.variationSelectorForChar(0xfe_0f), expected: true },
            { actual: CodePointSetData.variationSelectorForChar(0x41), expected: false },
            { actual: Bidi.levelIsRtl(Bidi.levelRtl()), expected: true },
            { actual: Bidi.levelIsRtl(Bidi.levelLtr()), expected: false },
            { actual: Bidi.levelIsLtr(Bidi.levelLtr()), expected: true },
            { actual: Bidi.levelIsLtr(Bidi.levelRtl()), expected: false },
        ] as const;
        checks.forEach(({ actual, expected }) => {
            assert.strictEqual(actual, expected);
        });
    });

    it('implements Symbol.iterator on CodePointRangeIterator and all UTF-16 BreakIterators', () => {
        const expectedHex = [...Array.range(0x30, 0x39), ...Array.range(0x41, 0x46), ...Array.range(0x61, 0x66)];
        assert.deepStrictEqual([...CodePointSetData.createAsciiHexDigit().iterRanges()], expectedHex);
        assert.deepStrictEqual([...LineSegmenter.createAuto().segment('hello world')], [0, 6, 11]);
        assert.deepStrictEqual([...WordSegmenter.createAuto().segment('hello, world!')], [0, 5, 6, 7, 12, 13]);
        assert.deepStrictEqual([...new GraphemeClusterSegmenter().segment('a\u{0301}\u{1F468}\u{200D}\u{1F469}')], [0, 2, 7]);
    });

    it.prop(
        'yields strictly ascending UTF-16 line break offsets starting at 0 and ending at text length',
        { text: Schema.String.check(Schema.isMaxLength(64)) },
        ({ text }) => {
            const offsets = [...LineSegmenter.createAuto().segment(text)];
            assert.strictEqual(offsets[0], 0);
            assert.strictEqual(offsets.at(-1), text.length);
            assert.isTrue(Array.window(offsets, 2).every(([left, right]) => left < right));
        },
        { arbitrary: { seed: 4101 } },
    );
});

describe('@rasm/icu Unicode 17 line breaking and SEA dictionaries', () => {
    it('enforces Unicode 17 UAX #14 line break rules and strictness/word options', () => {
        const strict = LineSegmenter.forNonComplexScriptsWithOptions(null, { strictness: LineBreakStrictness.Strict, wordOption: LineBreakWordOption.Normal });
        const loose = LineSegmenter.forNonComplexScriptsWithOptions(null, { strictness: LineBreakStrictness.Loose, wordOption: LineBreakWordOption.Normal });
        const breakAll = LineSegmenter.forNonComplexScriptsWithOptions(null, { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.BreakAll });
        const keepAll = LineSegmenter.forNonComplexScriptsWithOptions(null, { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.KeepAll });

        assert.deepStrictEqual([...strict.segment('あっ')], [0, 2]);
        assert.deepStrictEqual([...loose.segment('あっ')], [0, 1, 2]);
        assert.deepStrictEqual([...strict.segment('-a')], [0, 2]);
        assert.deepStrictEqual([...strict.segment('a-b')], [0, 2, 3]);
        assert.deepStrictEqual([...breakAll.segment('ab cd')], [0, 1, 3, 4, 5]);
        assert.deepStrictEqual([...keepAll.segment('東京 京都')], [0, 3, 5]);
    });

    it('segments Japanese with baked cjdict and Southeast Asian scripts with the dictionaries postcard blob', () => {
        assert.deepStrictEqual([...WordSegmenter.createDictionary().segment('東京都渋谷区')], [0, 2, 3, 5, 6]);

        const seaCases = [
            { locale: 'th', words: ['ภาษา', 'ไทย', 'ง่าย', 'นิด', 'เดียว'] },
            { locale: 'my', words: ['မြန်မာဘာသာ', 'စကား'] },
            { locale: 'km', words: ['ភាសាខ្មែរ', 'មាន', 'ប្រវត្តិ', 'យូរលង់'] },
            { locale: 'lo', words: ['ພາສາ', 'ລາວ', 'ເປັນ', 'ພາສາ', 'ປະຈຳ', 'ຊາດ'] },
        ] as const;
        seaCases.forEach(({ locale, words }) => {
            const text = words.join('');
            const offsets = Array.scan(words, 0, (at, word) => at + word.length);
            const loc = Locale.fromString(locale);
            const wordOffsets = [...WordSegmenter.createDictionaryWithContentLocaleAndProvider(dictionaries, loc).segment(text)];
            const lineOffsets = [...LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, loc, { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.Normal }).segment(text)];
            assert.deepStrictEqual(wordOffsets, offsets, `${locale} word boundaries`);
            assert.deepStrictEqual(lineOffsets, offsets, `${locale} line boundaries`);
        });
    });
});
