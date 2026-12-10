import { assert, describe, it } from '@effect/vitest';
import { Array, Schema } from 'effect';
import { Bidi, CaseMapper, CodePointSetData, GraphemeClusterSegmenter, LeadingAdjustment, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, TrailingCase, WordSegmenter } from 'icu';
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
            assert.strictEqual(typeof actual, 'boolean');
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

describe('@rasm/icu Unicode 17 line breaking, SEA dictionaries, case mapping, and bidi', () => {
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
        const jpBreaks = [...WordSegmenter.createDictionary().segment('東京都渋谷区')];
        assert.isAbove(jpBreaks.length, 2);
        assert.strictEqual(jpBreaks.at(-1), 6);

        const seaCases = [
            { locale: 'th', text: 'ภาษาไทยง่ายนิดเดียว' },
            { locale: 'my', text: 'မြန်မာဘာသာစကား' },
            { locale: 'km', text: 'ភាសាខ្មែរមានប្រវត្តិយូរលង់' },
            { locale: 'lo', text: 'ພາສາລາວເປັນພາສາປະຈຳຊາດ' },
        ] as const;
        seaCases.forEach(({ locale, text }) => {
            const loc = Locale.fromString(locale);
            const wordOffsets = [...WordSegmenter.createDictionaryWithContentLocaleAndProvider(dictionaries, loc).segment(text)];
            const lineOffsets = [...LineSegmenter.dictionaryWithOptionsAndProvider(dictionaries, loc, { strictness: LineBreakStrictness.Normal, wordOption: LineBreakWordOption.Normal }).segment(text)];
            assert.isAbove(wordOffsets.length, 2, `${locale} word segmentation should find internal dictionary breaks`);
            assert.isAbove(lineOffsets.length, 2, `${locale} line segmentation should find internal dictionary breaks`);
            assert.strictEqual(wordOffsets.at(-1), text.length);
            assert.strictEqual(lineOffsets.at(-1), text.length);
        });
    });

    it.each([
        { label: 'Turkish uppercase dotted i', locale: 'tr', op: 'upper', input: 'i', expected: '\u{0130}' },
        { label: 'Turkish lowercase dotless I', locale: 'tr', op: 'lower', input: 'I', expected: '\u{0131}' },
        { label: 'Greek final sigma', locale: 'el', op: 'lower', input: 'ΟΔΟΣ', expected: 'οδος' },
        { label: 'Greek uppercase strips tonos and inserts dialytika', locale: 'el', op: 'upper', input: 'καλημέρα ήί', expected: 'ΚΑΛΗΜΕΡΑ ΗΪ' },
        { label: 'German eszett uppercase', locale: 'de', op: 'upper', input: 'straße', expected: 'STRASSE' },
        { label: 'Dutch IJ titlecase', locale: 'nl', op: 'title', input: 'ijssel', expected: 'IJssel' },
        { label: 'Lithuanian accented I retains combining dot', locale: 'lt', op: 'lower', input: '\u{00CC}', expected: 'i\u{0307}\u{0300}' },
    ] as const)('maps locale-sensitive casing for $label', ({ locale, op, input, expected }) => {
        const loc = Locale.fromString(locale);
        const ops = {
            upper: () => CaseMapper.uppercaseWithCompiledData(input, loc),
            lower: () => CaseMapper.lowercaseWithCompiledData(input, loc),
            title: () => CaseMapper.titlecaseSegmentWithOnlyCaseCompiledData(input, loc, { leadingAdjustment: LeadingAdjustment.None, trailingCase: TrailingCase.Lower }),
        };
        assert.strictEqual(ops[op](), expected);
    });

    it('computes UAX #9 bidi embedding levels, visual reordering, and survives repeated WASM allocations', () => {
        const bidi = new Bidi();
        const mixed = bidi.forText('abc مرحبا 123', Bidi.levelLtr());
        assert.strictEqual(mixed.paragraphCount, 1);
        assert.strictEqual(mixed.levelAt(0), 0);
        assert.isTrue(Bidi.levelIsRtl(mixed.levelAt(4)));
        assert.strictEqual(mixed.levelAt(mixed.size - 1), 2);
        assert.deepStrictEqual([...bidi.reorderVisual([0, 1, 1, 2, 0]).asSlice], [0, 3, 2, 1, 4]);

        const repeated = Array.makeBy(500, (index) => [...LineSegmenter.createAuto().segment(`item-${index} value`)].at(-1));
        assert.strictEqual(repeated[499], 'item-499 value'.length);
    });
});
