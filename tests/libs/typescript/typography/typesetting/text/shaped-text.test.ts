import { assert, it } from '@effect/vitest';
import { sampleFont } from '@rasm/testing/sample-font';
import { TypesettingError } from '@rasm/typesetting/errors';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Span } from '@rasm/typesetting/text/span';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const OS2_WORDS = new Map([
    [2, 400],
    [3, 5],
    [5, 500],
    [6, 500],
    [8, 125],
    [9, 500],
    [10, 500],
    [12, 375],
]);
const FONT = sampleFont({
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 625, right: 500, top: 750 },
        { name: 'B', unicode: 0x42, advance: 375, left: 125, right: 250, top: 500 },
        { name: 'a', unicode: 0x61, advance: 500, left: 125, right: 375, top: 500 },
        { name: 'space', unicode: 0x20, advance: 250, right: 0, top: 0 },
        { name: 'beh', unicode: 0x06_28, advance: 625, right: 500, top: 500 },
        { name: 'acutecomb', unicode: 0x03_01, advance: 0, left: 125, bottom: 625, right: 375, top: 750 },
        { name: 'dotbelowcomb', unicode: 0x03_23, advance: 0, left: 125, bottom: -250, right: 250, top: -125 },
    ],
    tables: { kern: [0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -250], 'OS/2': Array.makeBy(39, (word) => OS2_WORDS.get(word) ?? 0) },
});
const SUPERIORS = sampleFont({
    glyphs: [
        { name: 'a', unicode: 0x61, advance: 500, right: 375, top: 500 },
        { name: 'a.superior', unicode: 0xe0_00, advance: 250, right: 200, bottom: 500, top: 750 },
    ],
    tables: { GSUB: [1, 0, 10, 30, 44, 1, 'DFLT', 8, 4, 0, 0, 0xff_ff, 1, 0, 1, 'sups', 8, 0, 1, 0, 1, 4, 1, 0, 1, 8, 1, 6, 1, 1, 1, 1], 'OS/2': Array.makeBy(39, (word) => OS2_WORDS.get(word) ?? 0) },
});
const rectangle = ([left, bottom, right, top]: readonly [number, number, number, number]) => [Point.of(left, bottom), Point.of(right, bottom), Point.of(right, top), Point.of(left, top), Point.of(left, bottom)];

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('ShapedText', (methods) => {
    methods.effect.each([
        {
            text: 'AB',
            options: {},
            kerning: 'Metrics' as const,
            glyphs: [
                { glyph: 1, cluster: 0, xAdvance: 10, xOffset: 0 },
                { glyph: 2, cluster: 1, xAdvance: 5, xOffset: -2.5 },
            ],
        },
        {
            text: 'AB',
            options: {},
            kerning: 'None' as const,
            glyphs: [
                { glyph: 1, cluster: 0, xAdvance: 12.5, xOffset: 0 },
                { glyph: 2, cluster: 1, xAdvance: 7.5, xOffset: 0 },
            ],
        },
        {
            text: 'AB',
            options: { direction: 'RTL' as const },
            kerning: 'None' as const,
            glyphs: [
                { glyph: 2, cluster: 1, xAdvance: 7.5, xOffset: 0 },
                { glyph: 1, cluster: 0, xAdvance: 12.5, xOffset: 0 },
            ],
        },
    ])(
        'places $text at size 20 under $kerning kerning and options $options as hb-shape positions the kern table pair A B of -250 units',
        Effect.fnUntraced(function* ({ text, options, kerning, glyphs }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ size: 20, kerning: { _tag: kerning } }).shape(text, options);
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.strictEqual(face.at({ size }).shape('A').advance(), 0.625 * size);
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.strictEqual(face.at().shape(text).direction, direction);
        }),
    );

    methods.effect.each([
        { text: 'AB', missing: [] },
        { text: 'A\u{10FFFD}B', missing: ['\u{10FFFD}'] },
        { text: 'ZZq', missing: ['Z', 'q'] },
    ])(
        'reports each code point of $text the face maps to .notdef once: $missing',
        Effect.fnUntraced(function* ({ text, missing }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.deepStrictEqual(face.at().shape(text).missing(), missing);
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ size: 20, kerning: { _tag: 'None' }, tracking, wordSpacing }).shape(text);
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ size: 20, kerning: { _tag: 'None' } }).shape('AB', { direction });
            assert.deepStrictEqual(
                shaped.space([[offset, 4]]).glyphs.map(({ glyph, xAdvance, xOffset }) => ({ glyph, xAdvance, xOffset })),
                glyphs,
            );
        }),
    );

    methods.effect(
        'writes decimal digits in the CLDR arab numbering system alongside unchanged letters',
        Effect.fnUntraced(function* () {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ numberingSystem: 'arab' }).shape('A20B6');
            assert.strictEqual(shaped.text, 'A\u0662\u0660B\u0666');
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ size: 20, caps, smallCapScale: 0.75, synthesis: { smallCaps } }).shape('Aa');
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const shaped = face.at({ size: 20, position, synthesis: { position: synthesized } }).shape('a');
            assert.deepStrictEqual(
                shaped.glyphs.map(({ glyph: id, xAdvance, yOffset, scale }) => ({ glyph: id, xAdvance, yOffset, scale: [scale.x, scale.y] })),
                [glyph],
            );
        }),
    );

    methods.effect(
        'moves a mark below its base down and a mark above it up by the mark offset, both along x',
        Effect.fnUntraced(function* (context) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const text = 'a\u0323\u0301';
            const original = face.at({ size: 20 }).shape(text).glyphs;
            const shifted = face.at({ size: 20, marks: { x: 0.125, y: 0.25 } }).shape(text).glyphs;

            context.expect(Array.zipWith(shifted, original, (after, before) => [after.xOffset - before.xOffset, after.yOffset - before.yOffset])).toStrictEqual([
                [0, 0],
                [context.expect.closeTo(2.5, 12), context.expect.closeTo(-5, 12)],
                [context.expect.closeTo(2.5, 12), context.expect.closeTo(5, 12)],
            ]);
        }),
    );

    methods.effect.each([
        { text: 'AB', kerning: 'Metrics', shift: -5 },
        { text: 'BA', kerning: 'Metrics', shift: 0 },
        { text: 'AB', kerning: 'None', shift: 0 },
    ] as const)(
        'measures the stated kerning between the two letters of $text under $kerning kerning at size 20 as $shift',
        Effect.fnUntraced(function* ({ text, kerning, shift }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            const between = face.at({ size: 20, kerning: { _tag: kerning } }).kerning(text);
            assert.strictEqual(between(Span.between(0, 1), Span.between(1, 2)), shift);
        }),
    );

    methods.effect.each([
        { text: 'AB', extents: Option.some(Box.make({ x: 0, y: 0, width: 12.5, height: 15 })) },
        { text: ' ', extents: Option.none() },
        { text: '', extents: Option.none() },
    ])(
        'bounds the ink of $text at size 20 by each glyph extent at its pen and offset',
        Effect.fnUntraced(function* ({ text, extents }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.deepStrictEqual(face.at({ size: 20 }).shape(text).extents(), extents);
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
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.strictEqual(face.at().shape(text).isUnsafeToBreak(cluster), unsafe);
        }),
    );

    methods.effect.each([
        { flags: [], glyphs: [1] },
        { flags: ['BOT'], glyphs: [2, 1] },
        { flags: ['BOT', 'BOT'], glyphs: [2, 1] },
    ] as const)(
        'sets a lone mark as glyphs $glyphs under the flags $flags, on a dotted circle where the text begins there',
        Effect.fnUntraced(function* ({ flags, glyphs }) {
            const face = yield* FontLoader.use((loader) =>
                loader.open(
                    sampleFont({
                        glyphs: [
                            { name: 'acutecomb', unicode: 0x03_01, advance: 0, left: 125, bottom: 625, right: 375, top: 750 },
                            { name: 'dottedcircle', unicode: 0x25_cc, advance: 500, right: 500, top: 500 },
                        ],
                    }),
                ),
            );
            assert.deepStrictEqual(
                face
                    .at()
                    .shape('\u{301}', { flags })
                    .glyphs.map(({ glyph }) => glyph),
                [...glyphs],
            );
        }),
    );

    methods.effect.each([
        { glyph: 1, bounds: [[0, 0, 0.5, 0.75]] },
        { glyph: 2, bounds: [[0.125, 0, 0.25, 0.5]] },
        { glyph: 8, bounds: [] },
    ] as const)(
        'draws glyph $glyph in em units as its moveto, its linetos, and the lineto back to the start HarfBuzz adds on close, and nothing past the last glyph',
        Effect.fnUntraced(function* ({ glyph, bounds }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.deepStrictEqual(face.at().outline(glyph), Path.fromPolygons(bounds.map(rectangle)));
        }),
    );

    methods.effect.each([
        {
            text: 'AB',
            character: { size: 20 },
            bounds: [
                [0, 0, 10, 15],
                [10, 0, 12.5, 10],
            ],
        },
        {
            text: 'Aa',
            character: { size: 20, caps: 'small-caps', smallCapScale: 0.75 },
            bounds: [
                [0, 0, 10, 15],
                [12.5, 0, 20, 11.25],
            ],
        },
        { text: 'a', character: { size: 20, position: 'super' }, bounds: [[1.25, 7.5, 3.75, 12.5]] },
    ] as const)(
        'places each glyph outline of $text at its pen, offset, and scale: the kerned B, the synthesized small capital, the synthesized superscript',
        Effect.fnUntraced(function* ({ text, character, bounds }) {
            const face = yield* FontLoader.use((loader) => loader.open(FONT));
            assert.deepStrictEqual(face.at(character).shape(text).drawing.outline(), Path.fromPolygons(bounds.map(rectangle)));
        }),
    );

    methods.effect(
        'cuts a shaped text at an offset HarfBuzz marks safe into the glyphs and advance each side has when shaped alone',
        Effect.fnUntraced(function* () {
            const font = (yield* FontLoader.use((loader) => loader.open(FONT))).at({ size: 20 });
            const shaped = font.shape('BAAB');
            const before = shaped.slice(Span.between(0, 2));
            const after = shaped.slice(Span.between(2, 4));
            assert.deepStrictEqual([before.advance(), after.advance()], [font.shape('BA').advance(), font.shape('AB').advance()]);
            assert.deepStrictEqual(
                after.glyphs.map(({ glyph, cluster }) => ({ glyph, cluster })),
                [
                    { glyph: 1, cluster: 2 },
                    { glyph: 2, cluster: 3 },
                ],
            );
        }),
    );

    methods.effect.each([{ tracking: 0 }, { tracking: 0.125 }])(
        'sets the superiors a font holds at full size and on the baseline, tracked by $tracking em or not',
        Effect.fnUntraced(function* ({ tracking }) {
            const face = yield* FontLoader.use((loader) => loader.open(SUPERIORS));
            const { glyphs } = face.at({ size: 20, position: 'super', tracking }).shape('a');
            assert.deepStrictEqual(
                glyphs.map(({ glyph, xAdvance, yOffset, scale }) => ({ glyph, xAdvance, yOffset, scale: [scale.x, scale.y] })),
                [{ glyph: 2, xAdvance: 5 + tracking * 20, yOffset: 0, scale: [1, 1] }],
            );
        }),
    );

    methods.effect(
        'takes a feature in the syntax of hb-shape beside a record, and refuses text that is no feature',
        Effect.fnUntraced(function* () {
            const font = (yield* FontLoader.use((loader) => loader.open(FONT))).at({ size: 20 });
            assert.strictEqual(font.shape('AB', { features: ['-kern'] }).advance(), font.shape('AB', { features: [{ tag: 'kern', value: 0 }] }).advance());
            assert.strictEqual(font.shape('ABAB', { features: ['kern[2:4]=0'] }).advance(), font.shape('AB').advance() + font.shape('AB', { features: ['-kern'] }).advance());
            const refused = Result.try(() => font.shape('AB', { features: ['kern=?'] }));
            assert.isTrue(Result.isFailure(refused) && Schema.is(TypesettingError)(refused.failure) && refused.failure.reason._tag === 'Unsupported');
        }),
    );
});
