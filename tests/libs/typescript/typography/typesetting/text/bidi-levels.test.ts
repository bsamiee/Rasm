import { assert, it } from '@effect/vitest';
import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { Span } from '@rasm/typesetting/text/span';
import { Array, Function, Order, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { text: 'hello', direction: 'LTR' },
    { text: 'مرحبا hello', direction: 'RTL' },
    { text: 'שלום hello', direction: 'RTL' },
    { text: '123 مرحبا', direction: 'RTL' },
    { text: '12345', direction: 'LTR' },
    { text: '', direction: 'LTR' },
    { text: '\u{2068}مرحبا\u{2069} hello', direction: 'LTR' },
    { text: '\u{2066}\u{2067}\u{5D0}\u{2069}\u{2069}\u{628}', direction: 'RTL' },
    { text: '\u{2069}مرحبا', direction: 'RTL' },
    { text: '\u{202B}abc', direction: 'LTR' },
    { text: '1\u{2029}مرحبا', direction: 'LTR' },
] as const)('takes $direction for $text from its first strong character outside isolates in its first paragraph (UAX #9 P2, P3)', ({ text, direction }) => {
    assert.strictEqual(BidiLevels.of(text).base(), direction);
});

it.each([
    { codes: [0x05_d0, 0x20, 0x31, 0x2d, 0x32], base: 'LTR', level: 0, levels: [1, 1, 2, 2, 2], order: [2, 3, 4, 1, 0] },
    { codes: [0x06_1c, 0x20, 0x31, 0x2d, 0x32], base: 'LTR', level: 0, levels: [1, 1, 2, 1, 2], order: [4, 3, 2, 1, 0] },
    { codes: [0x06_2a, 0x31, 0x2f, 0x32], base: undefined, level: 1, levels: [1, 2, 2, 2], order: [1, 2, 3, 0] },
    { codes: [0x31, 0x28, 0x05_d0, 0x29], base: 'LTR', level: 0, levels: [0, 0, 1, 0], order: [0, 1, 2, 3] },
    { codes: [0x61, 0x28, 0x06_61, 0x29], base: 'RTL', level: 1, levels: [2, 1, 2, 1], order: [3, 2, 1, 0] },
    { codes: [0x61, 0x28, 0x62, 0x29, 0x03_31], base: 'RTL', level: 1, levels: [2, 2, 2, 2, 2], order: [0, 1, 2, 3, 4] },
    { codes: [0x06_61, 0x09, 0x28, 0x06_62, 0x29], base: undefined, level: 0, levels: [2, 0, 1, 2, 1], order: [0, 1, 4, 3, 2] },
    { codes: [0x20_66, 0x29, 0x29, 0x06_61, 0x28, 0x06_27, 0x29], base: 'RTL', level: 1, levels: [1, 2, 2, 4, 3, 3, 3], order: [1, 2, 6, 5, 4, 3, 0] },
] as const)('resolves the paragraph level, line levels, and visual order of BidiCharacterTest.txt row $codes', ({ codes, base, level, levels, order }) => {
    const text = String.fromCodePoint(...codes);
    const info = BidiLevels.of(text, { direction: base });
    assert.deepStrictEqual({ level: info.paragraphs[0].level, levels: info.line(Span.of(text)), order: info.visual(Span.of(text)) }, { level, levels, order });
});

it.each([
    { text: 'abcd', base: 'LTR' as const, override: { span: Span.between(1, 3), direction: 'RTL' as const }, levels: [0, 1, 1, 0], order: [0, 2, 1, 3] },
    { text: '\u{5D0}\u{5D1}\u{5D2}\u{5D3}', base: 'RTL' as const, override: { span: Span.between(1, 3), direction: 'LTR' as const }, levels: [1, 2, 2, 1], order: [3, 1, 2, 0] },
])('forces $override.direction on [$override.span.start, $override.span.end) of a $base paragraph (UAX #9 X4, X5, X6)', ({ text, base, override, levels, order }) => {
    const info = BidiLevels.of(text, { direction: base, overrides: [override] });
    assert.deepStrictEqual({ levels: info.levels, order: info.visual(Span.of(text)) }, { levels, order });
});

it('resolves each paragraph after a paragraph separator to its own level (UAX #9 P1, P2, P3)', () => {
    assert.deepStrictEqual(
        BidiLevels.of('hello\u{2029}مرحبا').paragraphs.map(({ span: { start, end }, level }) => ({ start, end, level })),
        [
            { start: 0, end: 6, level: 0 },
            { start: 6, end: 11, level: 1 },
        ],
    );
});

it('repeats the level of a supplementary character on both UTF-16 code units and keeps them in order', () => {
    const text = '\u{1F600} مرحبا';
    const info = BidiLevels.of(text, { direction: 'LTR' });
    assert.deepStrictEqual({ levels: info.levels, order: info.visual(Span.of(text)) }, { levels: [0, 0, 0, 1, 1, 1, 1, 1], order: [0, 1, 2, 7, 6, 5, 4, 3] });
});

it('resets whitespace ending a line to the paragraph level that whitespace inside the paragraph keeps (UAX #9 L1)', () => {
    const info = BidiLevels.of('abc مرحبا   عالم abc', { direction: 'LTR' });
    const line = Span.between(0, 12);
    assert.deepStrictEqual(
        { paragraph: info.runs(line), line: info.runs(line, line) },
        {
            paragraph: [
                { span: Span.between(0, 4), level: 0, direction: 'LTR' },
                { span: Span.between(4, 12), level: 1, direction: 'RTL' },
            ],
            line: [
                { span: Span.between(0, 4), level: 0, direction: 'LTR' },
                { span: Span.between(4, 9), level: 1, direction: 'RTL' },
                { span: Span.between(9, 12), level: 0, direction: 'LTR' },
            ],
        },
    );
});

it.each([
    { levels: [0, 1, 1, 0], order: [0, 2, 1, 3] },
    { levels: [1, 2, 2, 1], order: [3, 1, 2, 0] },
    { levels: [2, 1, 0], order: [1, 0, 2] },
    { levels: [], order: [] },
])('reorders items of levels $levels into visual order $order (UAX #9 L2)', ({ levels, order }) => {
    assert.deepStrictEqual(
        BidiLevels.reorder(levels.map((level, index) => ({ level, index }))).map(({ index }) => index),
        order,
    );
});

it.prop('orders every UTF-16 code unit of mixed-direction text exactly once', { characters: Schema.Array(Schema.Literals(['a', 'b', ' ', '1', '2', '(', ')', 'م', 'ر', '\u{5D0}', '\u{1F600}', '\u{2067}', '\u{2069}', '\u{2029}'])).check(Schema.isBetweenLength(1, 24)) }, ({ characters }) => {
    const text = characters.join('');
    const info = BidiLevels.of(text);
    assert.deepStrictEqual({ units: info.levels.length, order: Array.sort(info.visual(Span.of(text)), Order.Number) }, { units: text.length, order: Array.makeBy(text.length, Function.identity) });
});

it('overrides directions by spans stated in any order', () => {
    const overrides = [
        { span: Span.between(4, 6), direction: 'RTL' as const },
        { span: Span.between(1, 2), direction: 'RTL' as const },
    ];
    assert.deepStrictEqual([BidiLevels.of('abcdef', { overrides }).levels, BidiLevels.of('abcdef', { overrides: overrides.toReversed() }).levels], Array.replicate([0, 1, 0, 0, 1, 1], 2));
});
