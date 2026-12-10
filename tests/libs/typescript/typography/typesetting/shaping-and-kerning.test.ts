import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { Face } from '@rasm/typography/font/face';
import { OpticalKerning } from '@rasm/typography/kerning/optical';
import { Outline } from '@rasm/typography/shaping/outline';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option, Schema, Stream } from 'effect';
import { Digest } from 'effect/crypto';
import { SyntheticFont } from '#/synthetic-font';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const SOURCE_SERIF_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography ShapedText, Outline, CharacterStyle and OpticalKerning', () => {
    it.layer(FACE_LAYER, { excludeTestServices: true })('shaping and kerning over real and synthetic faces', (methods) => {
        methods.effect(
            'isolates shared HarfBuzz BUFFER state across runs, scales advances linearly with size, formats numbering systems, and tracks missing code points',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const at12 = ShapedText.of(inter, ShapedText.Run.make({ text: 'Hello' }), CharacterStyle.make({ size: 12 }));
                const rtl = ShapedText.of(inter, ShapedText.Run.make({ text: 'AV', direction: Option.some('RTL') }), CharacterStyle.make({ size: 24, tracking: 0.1 }));
                const at24 = ShapedText.of(inter, ShapedText.Run.make({ text: 'Hello' }), CharacterStyle.make({ size: 24 }));
                assert.strictEqual(at12.direction, 'LTR');
                assert.strictEqual(rtl.direction, 'RTL');
                assert.closeTo(at24.advance(), at12.advance() * 2, 1e-3);

                const withMissing = ShapedText.of(inter, ShapedText.Run.make({ text: 'A\u{10FFFD}B' }), CharacterStyle.make({ size: 16 }));
                assert.deepStrictEqual(withMissing.missing, ['\u{10FFFD}']);

                const spaced = at12.space([[1, 5]]);
                assert.closeTo(spaced.advance(), at12.advance() + 5, 1e-6);

                const arabicDigits = yield* Schema.decodeEffect(Digits.System)('arab');
                const numbered = ShapedText.of(inter, ShapedText.Run.make({ text: '2026' }), CharacterStyle.make({ size: 16, numberingSystem: Option.some(arabicDigits) }));
                assert.strictEqual(numbered.text, '٢٠٢٦');
            }),
        );

        methods.effect(
            'synthesizes small caps, superscript/subscript, and separates above vs below combining mark shifts',
            Effect.fnUntraced(function* () {
                const probeData = SyntheticFont.build({
                    family: 'ShapingProbe',
                    glyphs: [
                        { name: 'A', unicode: 0x41, advance: 700, left: 50, bottom: 0, right: 650, top: 700 },
                        { name: 'a', unicode: 0x61, advance: 500, left: 50, bottom: 0, right: 450, top: 500 },
                        { name: 'acutecomb', unicode: 0x03_01, advance: 0, left: 150, bottom: 560, right: 300, top: 680 },
                        { name: 'dotbelowcomb', unicode: 0x03_23, advance: 0, left: 180, bottom: -140, right: 280, top: -40 },
                    ],
                });
                const probe = yield* Face.open(Face.Source.make({ data: probeData }));
                const normal = ShapedText.of(probe, ShapedText.Run.make({ text: 'Aa' }), CharacterStyle.make({ size: 20 }));
                const smallCaps = ShapedText.of(probe, ShapedText.Run.make({ text: 'Aa' }), CharacterStyle.make({ size: 20, caps: 'small-caps', smallCapScale: 0.75 }));
                const [normalFirst] = normal.glyphs;
                const [scFirst, scSecond] = smallCaps.glyphs;
                assert.isDefined(normalFirst);
                assert.isDefined(scFirst);
                assert.isDefined(scSecond);
                assert.strictEqual(scFirst.scale.x, 1);
                assert.closeTo(scSecond.scale.x, 0.75, 1e-6);
                assert.strictEqual(scSecond.glyph, normalFirst.glyph);

                const sup = ShapedText.of(probe, ShapedText.Run.make({ text: 'a' }), CharacterStyle.make({ size: 20, position: 'super' }));
                const sub = ShapedText.of(probe, ShapedText.Run.make({ text: 'a' }), CharacterStyle.make({ size: 20, position: 'sub' }));
                const [supGlyph] = sup.glyphs;
                const [subGlyph] = sub.glyphs;
                assert.isDefined(supGlyph);
                assert.isDefined(subGlyph);
                assert.isBelow(supGlyph.scale.y, 1);
                assert.isAbove(supGlyph.yOffset, 0);
                assert.isBelow(subGlyph.scale.y, 1);
                assert.isBelow(subGlyph.yOffset, 0);

                const unshifted = ShapedText.of(probe, ShapedText.Run.make({ text: 'a\u{0323}\u{0301}' }), CharacterStyle.make({ size: 20 }));
                const shifted = ShapedText.of(probe, ShapedText.Run.make({ text: 'a\u{0323}\u{0301}' }), CharacterStyle.make({ size: 20, marks: { x: 0.05, y: 0.1 } }));
                const [, baseBelow, baseAbove] = unshifted.glyphs;
                const [, movedBelow, movedAbove] = shifted.glyphs;
                assert.isDefined(baseBelow);
                assert.isDefined(baseAbove);
                assert.isDefined(movedBelow);
                assert.isDefined(movedAbove);
                assert.closeTo(movedAbove.yOffset - baseAbove.yOffset, 2, 1e-6);
                assert.closeTo(movedBelow.yOffset - baseBelow.yOffset, -2, 1e-6);
                assert.closeTo(movedAbove.xOffset - baseAbove.xOffset, 1, 1e-6);
            }),
        );

        methods.effect(
            'measures stated kerning, extracts Outline paths matching extents, computes upright and slanted OpticalKerning, and resolves CharacterStyle features',
            Effect.fnUntraced(function* () {
                const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
                const style = CharacterStyle.make({ size: 20 });
                const measure = ShapedText.measureKerning(serif, ShapedText.Run.make({ text: 'AV' }), style);
                const avKern = measure(Span.make({ start: 0, end: 1 }), Span.make({ start: 1, end: 2 }));
                assert.isBelow(avKern, 0);

                const shaped = ShapedText.of(serif, ShapedText.Run.make({ text: 'AV' }), style);
                const outline = Outline.text(shaped.placed(Point.zero), style.size, serif);
                const pathBounds = Option.getOrThrow(outline.bounds());
                const glyphBounds = Option.getOrThrow(shaped.extents());
                assert.closeTo(pathBounds.width, glyphBounds.width, 0.5);
                assert.closeTo(pathBounds.height, glyphBounds.height, 0.5);

                const kerner = OpticalKerning.make({ prior: Option.some({ depth: 0.25, scale: 0.5, residual: 0 }) });
                const bidi = BidiInfo.of('AV', Option.some('LTR'));
                const largeOptical = CharacterStyle.make({ size: 24, kerning: 'optical', language: Option.some('en') });
                const smallOptical = CharacterStyle.make({ size: 14, kerning: 'optical', language: Option.some('en') });
                const [upright] = yield* kerner
                    .kerns(
                        bidi,
                        [
                            { span: Span.make({ start: 0, end: 1 }), face: serif, synthesis: Face.Synthesis.make({}), style: largeOptical },
                            { span: Span.make({ start: 1, end: 2 }), face: serif, synthesis: Face.Synthesis.make({}), style: smallOptical },
                        ],
                        Option.none(),
                    )
                    .pipe(Stream.runCollect);
                assert.isDefined(upright);
                assert.deepStrictEqual(
                    upright.rows.map(({ index, length }) => ({ index, length })),
                    [{ index: 1, length: 1 }],
                );
                const [slanted] = yield* kerner
                    .kerns(
                        bidi,
                        [
                            { span: Span.make({ start: 0, end: 1 }), face: serif, synthesis: Face.Synthesis.make({ slant: Option.some(14) }), style: largeOptical },
                            { span: Span.make({ start: 1, end: 2 }), face: serif, synthesis: Face.Synthesis.make({ slant: Option.some(14) }), style: smallOptical },
                        ],
                        Option.none(),
                    )
                    .pipe(Stream.runCollect);
                assert.isDefined(slanted);
                assert.deepStrictEqual(
                    slanted.rows.map(({ index, length }) => ({ index, length })),
                    [{ index: 1, length: 1 }],
                );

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
            }),
        );
    });
});
