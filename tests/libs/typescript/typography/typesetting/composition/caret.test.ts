import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Caret } from '@rasm/typography/composition/caret';
import { Paragraph } from '@rasm/typography/composition/paragraph';
import { Face } from '@rasm/typography/font/face';
import { FontStack } from '@rasm/typography/font/stack';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Span } from '@rasm/typography/text/span';
import { Effect, Layer, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLYPHS = [
    { name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 },
    { name: 'B', unicode: 0x42, advance: 750, right: 650, top: 700 },
    { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
    { name: 'alpha', unicode: 0x03_b1, advance: 250, right: 200, top: 500 },
    { name: 'alef', unicode: 0x05_d0, advance: 375, right: 300, top: 600 },
    { name: 'bet', unicode: 0x05_d1, advance: 625, right: 500, top: 600 },
    { name: 'f', unicode: 0x66, advance: 375, right: 300, top: 700 },
    { name: 'i', unicode: 0x69, advance: 250, right: 150, top: 700 },
    { name: 'f_i', unicode: 0xe0_00, advance: 625, right: 550, top: 700 },
    { name: 'acutecomb', unicode: 0x03_01, advance: 0, right: 0, top: 0 },
];
const LIGATURE_SUBSTITUTION = [1, 0, 10, 30, 44, 1, 'DFLT', 8, 4, 0, 0, 0xff_ff, 1, 0, 1, 'liga', 8, 0, 1, 0, 1, 4, 4, 0, 1, 8, 1, 8, 1, 14, 1, 1, 7, 1, 4, 9, 2, 8];
const LIGATURE_CARET = [1, 0, 0, 0, 12, 0, 6, 1, 12, 1, 1, 9, 1, 4, 1, 250];

// --- [OPERATIONS] ----------------------------------------------------------------------

const caretOf = Effect.fnUntraced(function* (text: string, options?: Parameters<typeof syntheticFont>[1]) {
    const face = yield* Face.open(Face.Source.make({ data: syntheticFont({ glyphs: GLYPHS }, options) }));
    const paragraph = yield* Paragraph.of(text, ParagraphStyle.make({}), [Paragraph.Styled.Text({ span: Span.of(text), style: CharacterStyle.make({ size: 8 }), font: FontStack.of([face]) })]);
    const [line] = paragraph.compose(100);
    return Caret.of(paragraph, line);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto), { excludeTestServices: true })('Caret', (methods) => {
    methods.effect.each([
        {
            text: 'ABA',
            positions: [
                { offset: 0, x: 0, level: 0 },
                { offset: 1, x: 4, level: 0 },
                { offset: 2, x: 10, level: 0 },
                { offset: 3, x: 14, level: 0 },
            ],
        },
        {
            text: 'A\u0301B',
            positions: [
                { offset: 0, x: 0, level: 0 },
                { offset: 2, x: 4, level: 0 },
                { offset: 3, x: 10, level: 0 },
            ],
        },
        {
            text: 'A\u03B1',
            positions: [
                { offset: 0, x: 0, level: 0 },
                { offset: 1, x: 4, level: 0 },
                { offset: 2, x: 6, level: 0 },
            ],
        },
        {
            text: 'AB \u05D0\u05D1',
            positions: [
                { offset: 0, x: 0, level: 0 },
                { offset: 1, x: 4, level: 0 },
                { offset: 2, x: 10, level: 0 },
                { offset: 3, x: 12, level: 0 },
                { offset: 3, x: 20, level: 1 },
                { offset: 4, x: 17, level: 1 },
                { offset: 5, x: 12, level: 1 },
            ],
        },
    ])(
        'places one caret per UAX #29 grapheme boundary of $text, two where UAX #9 embedding levels meet',
        Effect.fnUntraced(function* ({ text, positions }, testContext) {
            testContext.expect((yield* caretOf(text)).positions).toStrictEqual(positions);
        }),
    );

    methods.effect.each([
        { name: 'no GSUB', options: {}, x: 3 },
        { name: 'a GSUB ligature and no GDEF caret', options: { tables: { GSUB: LIGATURE_SUBSTITUTION } }, x: 5 / 2 },
        { name: 'a GSUB ligature and a GDEF ligature caret at 250 units', options: { tables: { GSUB: LIGATURE_SUBSTITUTION, GDEF: LIGATURE_CARET } }, x: (250 / 1000) * 8 },
    ] as const)(
        'puts the caret between f and i at $x with $name',
        Effect.fnUntraced(function* ({ options, x }) {
            assert.deepStrictEqual((yield* caretOf('fi', options)).positions, [
                { offset: 0, x: 0, level: 0 },
                { offset: 1, x, level: 0 },
                { offset: 2, x: 5, level: 0 },
            ]);
        }),
    );

    methods.effect.each([
        { x: -5, hit: { offset: 0, affinity: 'after' } },
        { x: 3, hit: { offset: 1, affinity: 'before' } },
        { x: 19, hit: { offset: 3, affinity: 'after' } },
        { x: 13, hit: { offset: 5, affinity: 'before' } },
        { x: 30, hit: { offset: 3, affinity: 'after' } },
    ] as const)(
        'resolves a hit at x $x on a left-to-right line ending in right-to-left text to the nearest grapheme edge',
        Effect.fnUntraced(function* ({ x, hit }) {
            assert.deepStrictEqual((yield* caretOf('AB \u05D0\u05D1')).hit(x), hit);
        }),
    );

    methods.effect.each([
        {
            start: 1,
            end: 4,
            ranges: [
                { start: 4, end: 12 },
                { start: 17, end: 20 },
            ],
        },
        { start: 0, end: 5, ranges: [{ start: 0, end: 20 }] },
        { start: 2, end: 2, ranges: [] },
    ])(
        'highlights the logical selection [$start, $end) as visual ranges across a UAX #9 direction change',
        Effect.fnUntraced(function* ({ start, end, ranges }) {
            assert.deepStrictEqual((yield* caretOf('AB \u05D0\u05D1')).selection(Span.make({ start, end })), ranges);
        }),
    );

    methods.effect.prop(
        'resolves a hit at any caret of a left-to-right line back to that caret offset',
        { letters: Schema.NonEmptyArray(Schema.Literals(['A', 'B'])).check(Schema.isMaxLength(12)) },
        Effect.fnUntraced(function* ({ letters }) {
            const caret = yield* caretOf(letters.join(''));
            assert.deepStrictEqual(
                caret.positions.map(({ x }) => caret.hit(x).offset),
                caret.positions.map(({ offset }) => offset),
            );
        }),
    );
});
