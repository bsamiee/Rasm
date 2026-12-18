import { gzipSync } from 'node:zlib';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Paint } from '@rasm/typography/font/paint';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SRGB = Color.gamuts.sRGB.space;
const FOREGROUND = Color.of(SRGB, [0, 0.5, 0]);
const GLYPHS = [
    { name: 'A', unicode: 0x41, advance: 625, right: 500, top: 750 },
    { name: 'B', unicode: 0x42, advance: 375, left: 125, right: 250, top: 500 },
    { name: 'C', unicode: 0x43, advance: 625, right: 500, top: 750 },
    { name: 'D', unicode: 0x44, advance: 625, right: 500, top: 750 },
];
const LAYERED = Face.Source.make({
    data: syntheticFont({
        glyphs: GLYPHS,
        palettes: [
            ['#ff0000', '#0000ff'],
            ['#00ff00', '#ffff00'],
        ],
        layers: new Map([
            [
                3,
                [
                    { glyph: 1, paletteIndex: 0 },
                    { glyph: 2, paletteIndex: 1 },
                ],
            ],
            [4, [{ glyph: 1, paletteIndex: 0xff_ff }]],
        ]),
    }),
});
const ENCODER = new TextEncoder();
const DOCUMENT = '<svg xmlns="http://www.w3.org/2000/svg"><rect id="glyph1" width="500" height="750"/></svg>';
const A_OUTLINE = Path.fromPolygons([[Point.of(0, 0), Point.of(0.5, 0), Point.of(0.5, 0.75), Point.of(0, 0.75), Point.of(0, 0)]]);
const B_OUTLINE = Path.fromPolygons([[Point.of(0.125, 0), Point.of(0.25, 0), Point.of(0.25, 0.5), Point.of(0.125, 0.5), Point.of(0.125, 0)]]);
const FACE_LAYER = Layer.provideMerge(Face.layer(4), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const documented = (stored: Uint8Array) => Face.Source.make({ data: syntheticFont({ glyphs: GLYPHS }, { tables: { 'SVG ': [0, 0, 10, 0, 0, 1, 1, 1, 0, 14, 0, stored.byteLength, stored] } }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Paint', (methods) => {
    methods.effect.each([
        {
            glyph: 3,
            palette: {},
            paint: Paint.cases.Group.make({
                mode: 'SRC_OVER',
                children: [Paint.cases.Glyph.make({ path: A_OUTLINE, child: Paint.cases.Solid.make({ color: Color.of(SRGB, [1, 0, 0]) }) }), Paint.cases.Glyph.make({ path: B_OUTLINE, child: Paint.cases.Solid.make({ color: Color.of(SRGB, [0, 0, 1]) }) })],
            }),
        },
        {
            glyph: 3,
            palette: { base: 1 },
            paint: Paint.cases.Group.make({
                mode: 'SRC_OVER',
                children: [Paint.cases.Glyph.make({ path: A_OUTLINE, child: Paint.cases.Solid.make({ color: Color.of(SRGB, [0, 1, 0]) }) }), Paint.cases.Glyph.make({ path: B_OUTLINE, child: Paint.cases.Solid.make({ color: Color.of(SRGB, [1, 1, 0]) }) })],
            }),
        },
        { glyph: 4, palette: {}, paint: Paint.cases.Glyph.make({ path: A_OUTLINE, child: Paint.cases.Solid.make({ color: FOREGROUND }) }) },
    ])(
        'fills each COLRv0 layer of glyph $glyph under palette $palette with its CPAL entry, entry 0xFFFF with the foreground, layers over each other in order',
        Effect.fnUntraced(function* ({ glyph, palette, paint }) {
            const face = yield* Face.open(LAYERED);
            assert.deepStrictEqual(yield* Paint.of(face, glyph, { palette, foreground: FOREGROUND }), Option.some(paint));
        }),
    );

    methods.effect.each([{ gzip: true }, { gzip: false }])(
        'paints the OpenType SVG document of glyph 1 stored with gzip $gzip, flipped from y-down SVG units to y-up em',
        Effect.fnUntraced(function* ({ gzip }) {
            const face = yield* Face.open(documented(gzip ? gzipSync(DOCUMENT) : ENCODER.encode(DOCUMENT)));
            assert.deepStrictEqual(
                yield* Paint.of(face, 1, { foreground: FOREGROUND }),
                Option.some(Paint.cases.Transform.make({ matrix: Transform.make({ a: 1 / 1000, b: 0, c: 0, d: -1 / 1000, e: 0, f: 0 }), child: Paint.cases.Svg.make({ document: DOCUMENT, glyph: 1 }) })),
            );
        }),
    );

    methods.effect(
        'refuses an SVG document whose gzip stream ends early as unreadable',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(documented(gzipSync(DOCUMENT).subarray(0, 16)));
            assert.strictEqual((yield* Effect.flip(Paint.of(face, 1, { foreground: FOREGROUND }))).reason._tag, 'Unreadable');
        }),
    );

    methods.effect.each([
        { source: LAYERED, glyph: 1 },
        { source: documented(ENCODER.encode(DOCUMENT)), glyph: 2 },
    ])(
        'paints nothing for glyph $glyph, which neither a COLR base glyph record nor an SVG document range covers',
        Effect.fnUntraced(function* ({ source, glyph }) {
            const face = yield* Face.open(source);
            assert.deepStrictEqual(yield* Paint.of(face, glyph, { foreground: FOREGROUND }), Option.none());
        }),
    );
});
