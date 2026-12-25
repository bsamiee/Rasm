import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import type { Line } from '@rasm/typesetting/composition/line';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Paragraph } from '@rasm/typesetting/paragraph';
import { Span } from '@rasm/typesetting/text/span';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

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

const lineOf = Effect.fnUntraced(function* (text: string, options?: Pick<NonNullable<Parameters<typeof sampleFont>[0]>, 'tables'>) {
    const face = yield* FontLoader.use((loader) => loader.open(sampleFont({ glyphs: GLYPHS, ...options })));
    const paragraph = yield* Paragraph.of(text, { families: [[face]], character: { size: 8 } });
    return paragraph.compose(100)[0];
});
const FONT = sampleFont({ glyphs: [{ name: 'A', unicode: 0x41, advance: 500, right: 400, top: 700 }] });

const setOnPath = Effect.fnUntraced(function* (points: readonly Point[], options?: Parameters<Line['placeOnPath']>[1]) {
    const face = yield* FontLoader.use((loader) => loader.open(FONT));
    const paragraph = yield* Paragraph.of('AA', { families: [[face]], character: { size: 8 } });
    return paragraph.compose(100)[0].placeOnPath(Path.fromPolygons([points], { closed: false }), options);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('Line', (methods) => {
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
            testContext.expect((yield* lineOf(text)).carets()).toStrictEqual(positions);
        }),
    );

    methods.effect.each([
        { name: 'no GSUB', options: {}, x: 3 },
        { name: 'a GSUB ligature and no GDEF caret', options: { tables: { GSUB: LIGATURE_SUBSTITUTION } }, x: 5 / 2 },
        { name: 'a GSUB ligature and a GDEF ligature caret at 250 units', options: { tables: { GSUB: LIGATURE_SUBSTITUTION, GDEF: LIGATURE_CARET } }, x: (250 / 1000) * 8 },
    ] as const)(
        'puts the caret between f and i at $x with $name',
        Effect.fnUntraced(function* ({ options, x }) {
            assert.deepStrictEqual((yield* lineOf('fi', options)).carets(), [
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
            assert.deepStrictEqual((yield* lineOf('AB \u05D0\u05D1')).hit(x), hit);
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
            assert.deepStrictEqual((yield* lineOf('AB \u05D0\u05D1')).selection(Span.between(start, end)), ranges);
        }),
    );

    methods.effect.prop(
        'resolves a hit at any caret of a left-to-right line back to that caret offset',
        { letters: Schema.NonEmptyArray(Schema.Literals(['A', 'B'])).check(Schema.isMaxLength(12)) },
        Effect.fnUntraced(function* ({ letters }) {
            const line = yield* lineOf(letters.join(''));
            const carets = line.carets();
            assert.deepStrictEqual(
                carets.map(({ x }) => line.hit(x).offset),
                carets.map(({ offset }) => offset),
            );
        }),
    );

    methods.effect.each([
        { side: 'left' as const, transforms: [Transform.make({ a: 8, b: 0, c: 0, d: -8, e: 0, f: 0 }), Transform.make({ a: 8, b: 0, c: 0, d: -8, e: 4, f: 0 })] },
        { side: 'right' as const, transforms: [Transform.make({ a: -8, b: 0, c: 0, d: 8, e: 8, f: 0 }), Transform.make({ a: -8, b: 0, c: 0, d: 8, e: 4, f: 0 })] },
    ])(
        'orients each glyph along the tangent of a straight path on its $side side',
        Effect.fnUntraced(function* ({ side, transforms }) {
            assert.deepStrictEqual(
                (yield* setOnPath([Point.of(0, 0), Point.of(8, 0)], { side })).map(({ transform }) => transform),
                transforms,
            );
        }),
    );

    methods.effect.each([
        { start: 2, origins: [2, 6] },
        { start: 3, origins: [3] },
        { start: -3, origins: [1] },
    ])(
        'drops each glyph whose advance midpoint falls off an 8 px path at startOffset $start',
        Effect.fnUntraced(function* ({ start, origins }) {
            assert.deepStrictEqual(
                (yield* setOnPath([Point.of(0, 0), Point.of(8, 0)], { start })).map(({ transform }) => [transform.e, transform.f]),
                origins.map((e) => [e, 0]),
            );
        }),
    );

    methods.effect.each([
        {
            name: 'around a corner',
            points: [Point.of(0, 0), Point.of(4, 0), Point.of(4, 64)],
            warped: [
                [Point.of(0, 0), Point.of(4, 4), Point.of(4, -8)],
                [Point.of(4, 0), Point.of(4, 8), Point.of(12, 4)],
            ],
        },
        { name: 'past the path end along its end tangent', points: [Point.of(0, 0), Point.of(4, 0)], warped: [[Point.of(0, 0), Point.of(8, 0), Point.of(4, -8)]] },
    ])(
        'warps glyph outline points $name',
        Effect.fnUntraced(function* ({ points, warped }) {
            assert.deepStrictEqual(
                (yield* setOnPath(points)).map(({ warp }) => [Point.of(0, 0), Point.of(1, 0), Point.of(1 / 2, 1)].map(warp)),
                warped,
            );
        }),
    );
});
