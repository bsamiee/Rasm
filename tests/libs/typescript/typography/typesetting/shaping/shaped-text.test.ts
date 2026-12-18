import { assert, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Span } from '@rasm/typography/text/span';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT_METRICS = new Map([
    [5, 500],
    [6, 500],
    [8, 125],
    [9, 500],
    [10, 500],
    [12, 375],
]);
const RECTANGLES = Face.Source.make({
    data: syntheticFont(
        {
            glyphs: [
                { name: 'A', unicode: 0x41, advance: 625, right: 500, top: 750 },
                { name: 'B', unicode: 0x42, advance: 375, left: 125, right: 250, top: 500 },
                { name: 'a', unicode: 0x61, advance: 500, left: 125, right: 375, top: 500 },
                { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
                { name: 'beh', unicode: 0x06_28, advance: 625, right: 500, top: 500 },
                { name: 'acutecomb', unicode: 0x03_01, advance: 0, left: 125, bottom: 625, right: 375, top: 750 },
                { name: 'dotbelowcomb', unicode: 0x03_23, advance: 0, left: 125, bottom: -250, right: 250, top: -125 },
            ],
        },
        { tables: { kern: [0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -250], 'OS/2': Array.makeBy(39, (word) => SCRIPT_METRICS.get(word) ?? 0) } },
    ),
});
const FACE_LAYER = Layer.provideMerge(Face.layer(4), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('ShapedText', (methods) => {
    methods.effect.each([
        {
            text: 'AB',
            direction: Option.none(),
            kerning: 'metrics' as const,
            glyphs: [
                { glyph: 1, cluster: 0, xAdvance: 10, xOffset: 0 },
                { glyph: 2, cluster: 1, xAdvance: 5, xOffset: -2.5 },
            ],
        },
        {
            text: 'AB',
            direction: Option.none(),
            kerning: 'none' as const,
            glyphs: [
                { glyph: 1, cluster: 0, xAdvance: 12.5, xOffset: 0 },
                { glyph: 2, cluster: 1, xAdvance: 7.5, xOffset: 0 },
            ],
        },
        {
            text: 'AB',
            direction: Option.some('RTL' as const),
            kerning: 'none' as const,
            glyphs: [
                { glyph: 2, cluster: 1, xAdvance: 7.5, xOffset: 0 },
                { glyph: 1, cluster: 0, xAdvance: 12.5, xOffset: 0 },
            ],
        },
    ])(
        'places $text at size 20 under $kerning kerning and direction $direction as hb-shape positions the kern table pair A B of -250 units',
        Effect.fnUntraced(function* ({ text, direction, kerning, glyphs }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text, direction }), CharacterStyle.make({ size: 20, kerning }));
            assert.deepStrictEqual(
                shaped.glyphs.map(({ glyph, cluster, xAdvance, xOffset }) => ({ glyph, cluster, xAdvance, xOffset })),
                glyphs,
            );
        }),
    );

    methods.effect.prop(
        'advances glyph A by its 625-unit advance width scaled to any font size',
        { size: Schema.Finite.check(Schema.isBetween({ minimum: 2 ** -4, maximum: 2 ** 12 })) },
        Effect.fnUntraced(function* ({ size }) {
            const face = yield* Face.open(RECTANGLES);
            assert.strictEqual(ShapedText.of(face, ShapedText.Run.make({ text: 'A' }), CharacterStyle.make({ size })).advance(), 0.625 * size);
        }),
    );

    methods.effect.each([
        { text: 'AB', direction: 'LTR' },
        { text: '12', direction: 'LTR' },
        { text: '\u0628\u0628', direction: 'RTL' },
        { text: '\u0628', direction: 'RTL' },
    ] as const)(
        'reads direction $direction for $text with no stated direction as UAX #9 resolves its paragraph level',
        Effect.fnUntraced(function* ({ text, direction }) {
            const face = yield* Face.open(RECTANGLES);
            assert.strictEqual(ShapedText.of(face, ShapedText.Run.make({ text })).direction, direction);
        }),
    );

    methods.effect.each([
        { text: 'AB', missing: [] },
        { text: 'A\u{10FFFD}B', missing: ['\u{10FFFD}'] },
        { text: 'ZZq', missing: ['Z', 'q'] },
    ])(
        'reports each code point of $text the face maps to .notdef once: $missing',
        Effect.fnUntraced(function* ({ text, missing }) {
            const face = yield* Face.open(RECTANGLES);
            assert.deepStrictEqual(ShapedText.of(face, ShapedText.Run.make({ text })).missing, missing);
        }),
    );

    methods.effect.each([
        {
            text: 'AB',
            tracking: 0.125,
            wordSpacing: 0,
            glyphs: [
                { xAdvance: 15, xOffset: 0 },
                { xAdvance: 10, xOffset: 0 },
            ],
        },
        {
            text: 'A B',
            tracking: 0,
            wordSpacing: 0.25,
            glyphs: [
                { xAdvance: 12.5, xOffset: 0 },
                { xAdvance: 10, xOffset: 0 },
                { xAdvance: 7.5, xOffset: 0 },
            ],
        },
        {
            text: 'A B',
            tracking: 0.125,
            wordSpacing: 0.25,
            glyphs: [
                { xAdvance: 15, xOffset: 0 },
                { xAdvance: 12.5, xOffset: 0 },
                { xAdvance: 10, xOffset: 0 },
            ],
        },
        {
            text: '\u0628\u0628 \u0628',
            tracking: 0.125,
            wordSpacing: 0,
            glyphs: [
                { xAdvance: 12.5, xOffset: 0 },
                { xAdvance: 7.5, xOffset: 2.5 },
                { xAdvance: 12.5, xOffset: 0 },
                { xAdvance: 12.5, xOffset: 0 },
            ],
        },
    ])(
        'spaces $text at size 20 by letter-spacing $tracking em after each typographic character unit outside cursive joins and word-spacing $wordSpacing em after each word separator',
        Effect.fnUntraced(function* ({ text, tracking, wordSpacing, glyphs }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text }), CharacterStyle.make({ size: 20, kerning: 'none', tracking, wordSpacing }));
            assert.deepStrictEqual(
                shaped.glyphs.map(({ xAdvance, xOffset }) => ({ xAdvance, xOffset })),
                glyphs,
            );
        }),
    );

    methods.effect.each([
        {
            direction: 'LTR' as const,
            offset: 0,
            glyphs: [
                { glyph: 1, xAdvance: 12.5, xOffset: 0 },
                { glyph: 2, xAdvance: 7.5, xOffset: 0 },
            ],
        },
        {
            direction: 'LTR' as const,
            offset: 1,
            glyphs: [
                { glyph: 1, xAdvance: 16.5, xOffset: 0 },
                { glyph: 2, xAdvance: 7.5, xOffset: 0 },
            ],
        },
        {
            direction: 'LTR' as const,
            offset: 2,
            glyphs: [
                { glyph: 1, xAdvance: 12.5, xOffset: 0 },
                { glyph: 2, xAdvance: 11.5, xOffset: 0 },
            ],
        },
        {
            direction: 'RTL' as const,
            offset: 1,
            glyphs: [
                { glyph: 2, xAdvance: 7.5, xOffset: 0 },
                { glyph: 1, xAdvance: 16.5, xOffset: 4 },
            ],
        },
    ])(
        'adds 4 units after the character ending at offset $offset of AB set $direction, nothing before its start',
        Effect.fnUntraced(function* ({ direction, offset, glyphs }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text: 'AB', direction: Option.some(direction) }), CharacterStyle.make({ size: 20, kerning: 'none' }));
            assert.deepStrictEqual(
                shaped.space([[offset, 4]]).glyphs.map(({ glyph, xAdvance, xOffset }) => ({ glyph, xAdvance, xOffset })),
                glyphs,
            );
        }),
    );

    methods.effect(
        'writes the digits of 2026 in the arab numbering system of CLDR',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(RECTANGLES);
            const arab = yield* Schema.decodeEffect(Digits.System)('arab');
            assert.strictEqual(ShapedText.of(face, ShapedText.Run.make({ text: '2026' }), CharacterStyle.make({ numberingSystem: Option.some(arab) })).text, '\u0662\u0660\u0662\u0666');
        }),
    );

    methods.effect.each([
        {
            caps: 'small-caps' as const,
            smallCaps: 'auto' as const,
            glyphs: [
                { glyph: 1, xAdvance: 12.5, scale: [1, 1] },
                { glyph: 1, xAdvance: 9.375, scale: [0.75, 0.75] },
            ],
        },
        {
            caps: 'all-small-caps' as const,
            smallCaps: 'auto' as const,
            glyphs: [
                { glyph: 1, xAdvance: 9.375, scale: [0.75, 0.75] },
                { glyph: 1, xAdvance: 9.375, scale: [0.75, 0.75] },
            ],
        },
        {
            caps: 'small-caps' as const,
            smallCaps: 'none' as const,
            glyphs: [
                { glyph: 1, xAdvance: 12.5, scale: [1, 1] },
                { glyph: 3, xAdvance: 10, scale: [1, 1] },
            ],
        },
    ])(
        'sets Aa in $caps without smcp or c2sc in the face, synthesized as capitals scaled by 0.75 under font-synthesis-small-caps $smallCaps',
        Effect.fnUntraced(function* ({ caps, smallCaps, glyphs }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text: 'Aa' }), CharacterStyle.make({ size: 20, caps, smallCapScale: 0.75, synthesis: { weight: 'auto', smallCaps, position: 'auto', style: 'auto' } }));
            assert.deepStrictEqual(
                shaped.glyphs.map(({ glyph, xAdvance, scale }) => ({ glyph, xAdvance, scale: [scale.x, scale.y] })),
                glyphs,
            );
        }),
    );

    methods.effect.each([
        { position: 'super' as const, synthesized: 'auto' as const, glyph: { glyph: 3, xAdvance: 5, yOffset: 7.5, scale: [0.5, 0.5] } },
        { position: 'sub' as const, synthesized: 'auto' as const, glyph: { glyph: 3, xAdvance: 5, yOffset: -2.5, scale: [0.5, 0.5] } },
        { position: 'super' as const, synthesized: 'none' as const, glyph: { glyph: 3, xAdvance: 10, yOffset: 0, scale: [1, 1] } },
    ])(
        'sets a in $position position without sups or subs in the face from the OS/2 script size and offset under font-synthesis-position $synthesized',
        Effect.fnUntraced(function* ({ position, synthesized, glyph }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text: 'a' }), CharacterStyle.make({ size: 20, position, synthesis: { weight: 'auto', smallCaps: 'auto', position: synthesized, style: 'auto' } }));
            assert.deepStrictEqual(
                shaped.glyphs.map(({ glyph: id, xAdvance, yOffset, scale }) => ({ glyph: id, xAdvance, yOffset, scale: [scale.x, scale.y] })),
                [glyph],
            );
        }),
    );

    methods.effect(
        'moves a mark below its base down and a mark above it up by the mark offset, both along x',
        Effect.fnUntraced(function* (context) {
            const face = yield* Face.open(RECTANGLES);
            const run = ShapedText.Run.make({ text: 'a\u0323\u0301' });
            const placed = ShapedText.of(face, run, CharacterStyle.make({ size: 20 })).glyphs;
            const moved = ShapedText.of(face, run, CharacterStyle.make({ size: 20, marks: { x: 0.125, y: 0.25 } })).glyphs;

            context.expect(Array.zipWith(moved, placed, (after, before) => [after.xOffset - before.xOffset, after.yOffset - before.yOffset])).toStrictEqual([
                [0, 0],
                [context.expect.closeTo(2.5, 12), context.expect.closeTo(-5, 12)],
                [context.expect.closeTo(2.5, 12), context.expect.closeTo(5, 12)],
            ]);
        }),
    );

    methods.effect.each([
        { text: 'AB', kerning: 'metrics', shift: -5 },
        { text: 'BA', kerning: 'metrics', shift: 0 },
        { text: 'AB', kerning: 'none', shift: 0 },
    ] as const)(
        'measures the stated kerning between the two letters of $text under $kerning kerning at size 20 as $shift',
        Effect.fnUntraced(function* ({ text, kerning, shift }) {
            const face = yield* Face.open(RECTANGLES);
            const measure = ShapedText.measureKerning(face, ShapedText.Run.make({ text }), CharacterStyle.make({ size: 20, kerning }));
            assert.strictEqual(measure(Span.make({ start: 0, end: 1 }), Span.make({ start: 1, end: 2 })), shift);
        }),
    );

    methods.effect.each([
        { text: 'AB', extents: Option.some(Box.make({ x: 0, y: 0, width: 12.5, height: 15 })) },
        { text: ' ', extents: Option.none() },
        { text: '', extents: Option.none() },
    ])(
        'bounds the ink of $text at size 20 by each glyph extent at its pen and offset',
        Effect.fnUntraced(function* ({ text, extents }) {
            const face = yield* Face.open(RECTANGLES);
            assert.deepStrictEqual(ShapedText.of(face, ShapedText.Run.make({ text }), CharacterStyle.make({ size: 20 })).extents(), extents);
        }),
    );

    methods.effect.each([
        { text: 'AB', cluster: 1, unsafe: true },
        { text: 'BA', cluster: 1, unsafe: false },
        { text: 'AB', cluster: 0, unsafe: false },
        { text: 'AB', cluster: 2, unsafe: false },
    ])(
        'reports a break at cluster $cluster of $text unsafe: $unsafe, as HarfBuzz flags the glyph a kern pair joins',
        Effect.fnUntraced(function* ({ text, cluster, unsafe }) {
            const face = yield* Face.open(RECTANGLES);
            assert.strictEqual(ShapedText.of(face, ShapedText.Run.make({ text })).unsafe(cluster), unsafe);
        }),
    );
});
