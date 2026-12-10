import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { Face } from '@rasm/typography/font/face';
import { Variations } from '@rasm/typography/font/variations';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { Profile } from '@rasm/typography/kerning/profile';
import { Outline } from '@rasm/typography/shaping/outline';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option, Schema, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { Font as OpenTypeFont, Glyph, Path } from 'opentype.js';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const SOURCE_SERIF_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rectPath = (x0: number, y0: number, x1: number, y1: number): Path => {
    const path = new Path();
    path.moveTo(x0, y0);
    path.lineTo(x1, y0);
    path.lineTo(x1, y1);
    path.lineTo(x0, y1);
    path.close();
    return path;
};

const makeNoCapsFont = (): Uint8Array => {
    const font = new OpenTypeFont({
        familyName: 'ShapingProbe',
        styleName: 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        createdTimestamp: 1_700_000_000,
        glyphs: [
            new Glyph({ name: '.notdef', unicode: 0, advanceWidth: 500, path: rectPath(0, 0, 400, 600) }),
            new Glyph({ name: 'A', unicode: 0x41, advanceWidth: 700, path: rectPath(50, 0, 650, 700) }),
            new Glyph({ name: 'a', unicode: 0x61, advanceWidth: 500, path: rectPath(50, 0, 450, 500) }),
            new Glyph({ name: 'acutecomb', unicode: 0x03_01, advanceWidth: 0, path: rectPath(150, 560, 300, 680) }),
            new Glyph({ name: 'dotbelowcomb', unicode: 0x03_23, advanceWidth: 0, path: rectPath(180, -140, 280, -40) }),
        ],
    });
    return new Uint8Array(font.toArrayBuffer());
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography ShapedText, Outline, CharacterStyle, Profile, and OpticalKerning', () => {
    it.layer(FACE_LAYER, { excludeTestServices: true })('shaping and kerning over real and synthetic faces', (methods) => {
        methods.effect(
            'isolates shared HarfBuzz BUFFER state across runs, scales advances linearly with size, and tracks missing code points',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const at12 = ShapedText.of(inter, ShapedText.Run.make({ text: 'Hello' }), CharacterStyle.make({ size: 12 }));
                const rtl = ShapedText.of(inter, ShapedText.Run.make({ text: 'AV', direction: Option.some('RTL') }), CharacterStyle.make({ size: 24, tracking: 0.1 }));
                const at24 = ShapedText.of(inter, ShapedText.Run.make({ text: 'Hello' }), CharacterStyle.make({ size: 24 }));
                assert.strictEqual(at12.direction, 'LTR');
                assert.strictEqual(rtl.direction, 'RTL');
                assert.closeTo(at24.advance(), at12.advance() * 2, 1e-3);

                const withMissing = ShapedText.of(inter, ShapedText.Run.make({ text: 'A\u{10_FF_FD}B' }), CharacterStyle.make({ size: 16 }));
                assert.deepStrictEqual(withMissing.missing, ['\u{10_FF_FD}']);

                const spaced = at12.space([[1, 5]]);
                assert.closeTo(spaced.advance(), at12.advance() + 5, 1e-6);

                const arabicDigits = Schema.decodeSync(Digits.System)('arab');
                const numbered = ShapedText.of(inter, ShapedText.Run.make({ text: '2026' }), CharacterStyle.make({ size: 16, numberingSystem: Option.some(arabicDigits) }));
                assert.strictEqual(numbered.text, '٢٠٢٦');
            }),
        );

        methods.effect(
            'synthesizes small caps, superscript/subscript, and separates above vs below combining mark shifts',
            Effect.fnUntraced(function* () {
                const probe = yield* Face.open(Face.Source.make({ data: makeNoCapsFont() }));
                const normal = ShapedText.of(probe, ShapedText.Run.make({ text: 'Aa' }), CharacterStyle.make({ size: 20 }));
                const smallCaps = ShapedText.of(probe, ShapedText.Run.make({ text: 'Aa' }), CharacterStyle.make({ size: 20, caps: 'small-caps', smallCapScale: 0.75 }));
                assert.strictEqual(smallCaps.glyphs[0]?.scale.x, 1);
                assert.closeTo(smallCaps.glyphs[1]?.scale.x ?? 0, 0.75, 1e-6);
                assert.strictEqual(smallCaps.glyphs[1]?.glyph, normal.glyphs[0]?.glyph);

                const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
                const sup = ShapedText.of(serif, ShapedText.Run.make({ text: 'x' }), CharacterStyle.make({ size: 20, position: 'super' }));
                const base = ShapedText.of(serif, ShapedText.Run.make({ text: 'x' }), CharacterStyle.make({ size: 20 }));
                assert.isTrue((sup.glyphs[0]?.scale.y ?? 1) < 1 || sup.glyphs[0]?.glyph !== base.glyphs[0]?.glyph);

                const unshifted = ShapedText.of(probe, ShapedText.Run.make({ text: 'a\u{0301}\u{0323}' }), CharacterStyle.make({ size: 20 }));
                const shifted = ShapedText.of(probe, ShapedText.Run.make({ text: 'a\u{0301}\u{0323}' }), CharacterStyle.make({ size: 20, marks: { x: 0.05, y: 0.1 } }));
                assert.closeTo((shifted.glyphs[1]?.yOffset ?? 0) - (unshifted.glyphs[1]?.yOffset ?? 0), 2, 1e-6);
                assert.closeTo((shifted.glyphs[2]?.yOffset ?? 0) - (unshifted.glyphs[2]?.yOffset ?? 0), -2, 1e-6);
                assert.closeTo((shifted.glyphs[1]?.xOffset ?? 0) - (unshifted.glyphs[1]?.xOffset ?? 0), 1, 1e-6);
            }),
        );

        methods.effect(
            'measures stated kerning, extracts Outline paths matching extents, and computes Profile gaps and OpticalKerning',
            Effect.fnUntraced(function* () {
                const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
                const style = CharacterStyle.make({ size: 20 });
                const measure = ShapedText.measureKerning(serif, ShapedText.Run.make({ text: 'AV' }), style);
                const avKern = measure(Span.make({ start: 0, end: 1 }), Span.make({ start: 1, end: 2 }));
                assert.isBelow(avKern, 0);

                const shaped = ShapedText.of(serif, ShapedText.Run.make({ text: 'AV' }), style);
                const outline = Outline.text(shaped.placed(Point.zero), style.size, serif);
                const pathBounds = outline.bounds();
                const glyphBounds = shaped.extents();
                assert.isTrue(Option.isSome(pathBounds));
                assert.isTrue(Option.isSome(glyphBounds));
                const pb = Option.getOrThrow(pathBounds);
                const gb = Option.getOrThrow(glyphBounds);
                assert.closeTo(pb.width, gb.width, 0.5);
                assert.closeTo(pb.height, gb.height, 0.5);

                const profileA = Profile.of(ShapedText.of(serif, ShapedText.Run.make({ text: 'A' }), style), serif, { bandsPerEm: 100 });
                const profileV = Profile.of(ShapedText.of(serif, ShapedText.Run.make({ text: 'V' }), style), serif, { bandsPerEm: 100 });
                const gaps = Profile.measureGaps(profileA, profileV, { following: 'right', rise: 0 });
                assert.isAbove(gaps.size, 0);
                const bounded = profileA.bound('right', { slant: 0.1, top: 0.7, foot: 0 });
                assert.isAtLeast(bounded.right.size, profileA.right.size);

                const bidi = BidiInfo.of('AVATAR', Option.some('LTR'));
                const opticalStyle = CharacterStyle.make({ size: 20, kerning: 'optical', language: Option.some('en') });
                const results = yield* OpticalKerning.make({})
                    .kerns(bidi, [{ span: Span.of('AVATAR'), face: serif, synthesis: Face.Synthesis.make({}), style: opticalStyle }], Option.none())
                    .pipe(Stream.runCollect);
                assert.strictEqual(results.length, 1);
                assert.isAbove(results[0]?.rows.length ?? 0, 0);

                const merged = yield* CharacterStyle.merge(CharacterStyle.make({ features: { liga: 1 }, variations: { wght: 500 } }), {
                    features: { liga: null, smcp: 1 },
                    variations: { wght: null },
                    ligatures: { discretionary: 'discretionary-ligatures' },
                    alternates: { styleset: [1], characterVariant: [{ variant: 2, value: 1 }] },
                });
                const resolved = merged.resolveFeatures(false);
                assert.strictEqual(resolved['smcp'], 1);
                assert.strictEqual(resolved['dlig'], 1);
                assert.strictEqual(resolved['ss01'], 1);
                assert.strictEqual(resolved['cv02'], 1);
                assert.isUndefined(resolved['liga']);
                assert.isUndefined(merged.variations['wght']);
                assert.isDefined(Variations.font(serif, merged, Face.Synthesis.make({})));
            }),
        );
    });
});
