import { Buffer } from 'node:buffer';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Palette } from '@rasm/color/palette';
import { Raster } from '@rasm/color/raster';
import { ColorScheme } from '@rasm/color/scheme';
import { Pigment } from '@rasm/color/spectral/pigment';
import conformance from 'color-space/conformance.json' with { type: 'json' };
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Order, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const clamp01 = Order.clamp(Order.Number)({ minimum: 0, maximum: 1 });

const findRow = (from: string, to: string, input: readonly number[]) => {
    const row = conformance.rows.find((entry) => entry.f === from && entry.t === to && entry.in.length === input.length && entry.in.every((value, index) => value === input[index]));
    assert.isDefined(row, `conformance.json missing row ${from} -> ${to} [${input.join(', ')}]`);
    return row;
};

const assertDefined = <A>(value: A | undefined, label: string): A => {
    assert.isDefined(value, label);
    return value;
};

const assertCodecFailure = (result: Result.Result<unknown, { readonly reason: { readonly _tag: string }; readonly subject: string }>, format: 'ase' | 'aco' | 'dtcg') => {
    assert.isTrue(Result.isFailure(result), `expected ${format} codec failure`);
    if (Result.isFailure(result)) {
        assert.strictEqual(result.failure.reason._tag, 'Codec');
        assert.strictEqual(result.failure.subject, format);
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/color', () => {
    it.effect(
        'parses CSS Color 4 strings and Color.FromInput, matches color-space conformance vectors, preserves immutability on gamut mapping, and computes P3 cusps and Okhsl',
        Effect.fnUntraced(function* () {
            const missingHue = yield* Effect.fromResult(Color.parse('oklch(65% 0.15 none)'));
            assert.strictEqual(missingHue.space, spaces.OKLCH);
            assert.isNull(missingHue.coords[2]);
            assert.closeTo(missingHue.coords[0] ?? Number.NaN, 0.65, 1e-6, 'oklch L');
            assert.closeTo(missingHue.coords[1] ?? Number.NaN, 0.15, 1e-6, 'oklch C');

            const fromCssInput = yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)('oklch(65% 0.15 270)'));
            const fromColorInput = yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)(fromCssInput));
            assert.isTrue(fromColorInput.equals(fromCssInput));
            assert.isTrue(Result.isFailure(Schema.decodeResult(Color.FromInput)('not-a-color')));

            const rgbToLab = findRow('rgb', 'lab', [118, 84, 205]);
            const labFromHex = (yield* Effect.fromResult(Color.parse('#7654cd'))).to(spaces.Lab);
            assert.closeTo(labFromHex.coords[0] ?? Number.NaN, rgbToLab.out[0] ?? Number.NaN, 0.05, 'srgb->lab L');
            assert.closeTo(labFromHex.coords[1] ?? Number.NaN, rgbToLab.out[1] ?? Number.NaN, 0.05, 'srgb->lab a');
            assert.closeTo(labFromHex.coords[2] ?? Number.NaN, rgbToLab.out[2] ?? Number.NaN, 0.05, 'srgb->lab b');

            const rgbToP3 = findRow('rgb', 'p3', [255, 0, 0]);
            const p3FromRed = Color.of(spaces.sRGB, [1, 0, 0]).to(spaces.P3);
            Array.zip(p3FromRed.coords, rgbToP3.out).forEach(([actual, expected], channel) => {
                assert.closeTo(actual ?? Number.NaN, expected, 1e-4, `srgb->p3 channel ${channel}`);
            });

            const p3ToOklch = findRow('p3', 'oklch', [1, 1, 0]);
            const oklchFromP3Yellow = (yield* Effect.fromResult(Color.parse('color(display-p3 1 1 0)'))).to(spaces.OKLCH);
            assert.closeTo(oklchFromP3Yellow.coords[0] ?? Number.NaN, p3ToOklch.out[0] ?? Number.NaN, 1e-3, 'p3->oklch L');
            assert.closeTo(oklchFromP3Yellow.coords[1] ?? Number.NaN, p3ToOklch.out[1] ?? Number.NaN, 1e-3, 'p3->oklch C');
            assert.closeTo(oklchFromP3Yellow.coords[2] ?? Number.NaN, p3ToOklch.out[2] ?? Number.NaN, 0.1, 'p3->oklch h');

            const oklchToP3 = findRow('oklch', 'p3', [0.65, 0.15, 270]);
            const p3FromOklch = fromCssInput.to(spaces.P3);
            assert.closeTo(p3FromOklch.coords[0] ?? Number.NaN, oklchToP3.out[0] ?? Number.NaN, 1e-3, 'oklch->p3 R');
            assert.closeTo(p3FromOklch.coords[1] ?? Number.NaN, oklchToP3.out[1] ?? Number.NaN, 1e-3, 'oklch->p3 G');
            assert.closeTo(p3FromOklch.coords[2] ?? Number.NaN, oklchToP3.out[2] ?? Number.NaN, 1e-3, 'oklch->p3 B');

            const p3Red = Color.of(spaces.P3, [1, 0, 0]);
            const rec2020Green = yield* Effect.fromResult(Color.parse('color(rec2020 0 1 0)'));
            assert.isFalse(p3Red.inGamut(spaces.sRGB));
            assert.isFalse(rec2020Green.inGamut(spaces.sRGB));

            const mappedP3 = p3Red.toGamut({ space: spaces.sRGB, method: 'css' });
            const mappedRec2020 = rec2020Green.toGamut({ space: spaces.sRGB, method: 'raytrace' });
            assert.isTrue(mappedP3.inGamut(spaces.sRGB));
            assert.isTrue(mappedRec2020.inGamut(spaces.sRGB));
            assert.deepStrictEqual(p3Red.coords, [1, 0, 0]);
            assert.deepStrictEqual(rec2020Green.coords, [0, 1, 0]);

            assert.isFalse(Color.gamuts.P3.cusp(29).inGamut(spaces.sRGB));
            assert.isTrue(Color.gamuts.sRGB.cusp(29).inGamut(spaces.sRGB, 1e-4));
            assert.isFalse(Color.of(spaces.OKLCH, [0.65, 0.4, 29]).toGamut({ space: spaces.P3, method: spaces.OKLCH_sRGB.method }).inGamut(spaces.sRGB));

            const okhslP3 = p3Red.to(Color.gamuts.P3.okhsl);
            assert.closeTo(okhslP3.coords[1] ?? Number.NaN, 1, 1e-3, 'P3 primary Okhsl S');
            const roundTripped = okhslP3.to(spaces.P3);
            assert.closeTo(roundTripped.coords[0] ?? Number.NaN, 1, 2e-3, 'Okhsl P3 roundtrip R');
            assert.closeTo(roundTripped.coords[1] ?? Number.NaN, 0, 2e-3, 'Okhsl P3 roundtrip G');
            assert.closeTo(roundTripped.coords[2] ?? Number.NaN, 0, 2e-3, 'Okhsl P3 roundtrip B');
        }),
    );

    it.effect(
        'computes alpha-composited WCAG and APCA contrast, solves target contrast in gamut, and simulates linear-RGB Brettel 1997 tritanopia',
        Effect.fnUntraced(function* () {
            const semiBlack = yield* Effect.fromResult(Color.parse('rgba(0, 0, 0, 0.5)'));
            const white = Color.of(spaces.sRGB, [1, 1, 1]);
            const black = Color.of(spaces.sRGB, [0, 0, 0]);

            const wcagHalf = semiBlack.contrast(white);
            assert.closeTo(wcagHalf, 3.9767, 0.05, 'rgba(0,0,0,0.5) over #ffffff WCAG');

            const apcaDarkOnLight = semiBlack.contrast(white, 'APCA');
            const apcaLightOnDark = white.contrast(black, 'APCA');
            assert.isAbove(apcaDarkOnLight, 50);
            assert.isBelow(apcaLightOnDark, -100);

            const seed = Color.of(spaces.sRGB, [0.45, 0.58, 0.92]);
            const solved = seed.withContrast([white], { level: { WCAG21: 7 } });
            assert.isAtLeast(solved.contrast(white), 7);
            assert.isTrue(solved.inGamut(spaces.sRGB));

            const sample = Color.of(spaces.sRGB, [0.2, 0.7, 0.95]);
            const linearCoords = sample.to(spaces.sRGB_Linear).coords;
            const linR = linearCoords[0] ?? 0;
            const linG = linearCoords[1] ?? 0;
            const linB = linearCoords[2] ?? 0;
            const plane = 7.92482 * linR - 5.66475 * linG - 2.26007 * linB;
            const matrix =
                plane >= 0
                    ? [
                          [1.01354, 0.14268, -0.15622],
                          [-0.01181, 0.87561, 0.13619],
                          [0.07707, 0.81208, 0.11085],
                      ]
                    : [
                          [0.93337, 0.19999, -0.13336],
                          [0.05809, 0.82565, 0.11626],
                          [-0.37923, 1.13825, 0.24098],
                      ];
            const expectedLinear = matrix.map((row) => clamp01((row[0] ?? 0) * linR + (row[1] ?? 0) * linG + (row[2] ?? 0) * linB));
            const simulatedLinear = sample.simulate('tritanopia').to(spaces.sRGB_Linear).coords;
            assert.closeTo(simulatedLinear[0] ?? Number.NaN, expectedLinear[0] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear R');
            assert.closeTo(simulatedLinear[1] ?? Number.NaN, expectedLinear[1] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear G');
            assert.closeTo(simulatedLinear[2] ?? Number.NaN, expectedLinear[2] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear B');

            const gammaMachado = [1.255528 * 0.2 - 0.076749 * 0.7 - 0.178779 * 0.95, -0.078411 * 0.2 + 0.930809 * 0.7 + 0.147602 * 0.95, 0.004733 * 0.2 + 0.691367 * 0.7 + 0.3039 * 0.95];
            const simulatedSrgb = sample.simulate('tritanopia').to(spaces.sRGB).coords;
            const maxDiff = Math.max(Math.abs((simulatedSrgb[0] ?? 0) - (gammaMachado[0] ?? 0)), Math.abs((simulatedSrgb[1] ?? 0) - (gammaMachado[1] ?? 0)), Math.abs((simulatedSrgb[2] ?? 0) - (gammaMachado[2] ?? 0)));
            assert.isAbove(maxDiff, 0.05);

            const halfSimulated = sample.simulate('protanopia', 0.55);
            const lowerStep = sample.simulate('protanopia', 0.5);
            const upperStep = sample.simulate('protanopia', 0.6);
            assert.isAbove(halfSimulated.deltaE(lowerStep, '2000'), 0);
            assert.isAbove(halfSimulated.deltaE(upperStep, '2000'), 0);
        }),
    );

    it.effect(
        'round-trips multi-group palettes across ASE, ACO v1/v2, and standard/extended DTCG 2025.10 with exact Lab/CMYK scaling and rejects corrupt bytes with Codec errors',
        Effect.fnUntraced(function* () {
            const palette = Palette.make({
                name: 'Studio — فارسی 🎨',
                groups: [
                    Palette.Group.make({
                        name: 'Brand — فارسی 🎨',
                        swatches: [Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.85, 0.25, 0.15]) }, kind: 'global' }), Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, kind: 'spot' })],
                    }),
                    Palette.Group.make({
                        name: 'Print',
                        swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, kind: 'process' }), Palette.Swatch.make({ name: 'Neutral 50', value: { _tag: 'Gray', gray: 0.5 }, kind: 'process' })],
                    }),
                ],
                swatches: [],
            });

            const aseBytes = yield* Effect.fromResult(palette.toAse());
            const labTagOffset = Buffer.from(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).indexOf('LAB ');
            assert.isAtLeast(labTagOffset, 0, 'ASE LAB tag');
            const aseLabL = new DataView(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).getFloat32(labTagOffset + 4, false);
            assert.closeTo(aseLabL, 0.625, 1e-6, 'ASE wire L in [0, 1]');

            const aseDecoded = yield* Effect.fromResult(Palette.fromAse(aseBytes));
            assert.strictEqual(aseDecoded.groups.length, 2);
            const brandGroup = assertDefined(aseDecoded.groups[0], 'ASE brand group');
            const printGroup = assertDefined(aseDecoded.groups[1], 'ASE print group');
            const primarySwatch = assertDefined(brandGroup.swatches[0], 'ASE primary');
            const warmSwatch = assertDefined(brandGroup.swatches[1], 'ASE warm');
            const cyanSwatch = assertDefined(printGroup.swatches[0], 'ASE cyan');
            assert.strictEqual(brandGroup.name, 'Brand — فارسی 🎨');
            assert.strictEqual(primarySwatch.name, 'Primary 红');
            assert.strictEqual(primarySwatch.kind, 'global');
            assert.strictEqual(warmSwatch.name, 'Warm 太陽');
            assert.strictEqual(warmSwatch.kind, 'spot');
            assert.strictEqual(warmSwatch.value._tag, 'Color');
            if (warmSwatch.value._tag === 'Color') {
                assert.strictEqual(warmSwatch.value.color.space, spaces.Lab);
                assert.closeTo(warmSwatch.value.color.coords[0] ?? Number.NaN, 62.5, 1e-4, 'ASE roundtrip Lab L');
                assert.closeTo(warmSwatch.value.color.coords[1] ?? Number.NaN, 34.25, 1e-4, 'ASE roundtrip Lab a');
                assert.closeTo(warmSwatch.value.color.coords[2] ?? Number.NaN, -21.5, 1e-4, 'ASE roundtrip Lab b');
            }
            assert.strictEqual(cyanSwatch.value._tag, 'Cmyk');
            if (cyanSwatch.value._tag === 'Cmyk') {
                assert.closeTo(cyanSwatch.value.c, 0.8, 1e-5, 'ASE CMYK C');
                assert.closeTo(cyanSwatch.value.k, 0.2, 1e-5, 'ASE CMYK K');
            }

            const acoV2Bytes = yield* Effect.fromResult(palette.toAco(2));
            const acoView = new DataView(acoV2Bytes.buffer, acoV2Bytes.byteOffset, acoV2Bytes.byteLength);
            const cmykEntryOffset = 4 + 2 * 10;
            assert.strictEqual(acoView.getUint16(cmykEntryOffset, false), 2);
            assert.strictEqual(acoView.getUint16(cmykEntryOffset + 2, false), Math.round((1 - 0.8) * 65_535));

            const acoV2Decoded = yield* Effect.fromResult(Palette.fromAco(acoV2Bytes));
            assert.strictEqual(acoV2Decoded.swatches.length, 4);
            assert.strictEqual(assertDefined(acoV2Decoded.swatches[1], 'ACO v2 warm').name, 'Warm 太陽');
            const acoCmyk = assertDefined(acoV2Decoded.swatches[2], 'ACO v2 cyan').value;
            assert.strictEqual(acoCmyk._tag, 'Cmyk');
            if (acoCmyk._tag === 'Cmyk') {
                assert.closeTo(acoCmyk.c, 0.8, 1e-4, 'ACO v2 CMYK C');
                assert.closeTo(acoCmyk.m, 0.1, 1e-4, 'ACO v2 CMYK M');
                assert.closeTo(acoCmyk.k, 0.2, 1e-4, 'ACO v2 CMYK K');
            }

            const acoV1Bytes = yield* Effect.fromResult(palette.toAco(1));
            const acoV1Decoded = yield* Effect.fromResult(Palette.fromAco(acoV1Bytes));
            assert.strictEqual(acoV1Decoded.swatches.length, 4);
            const acoV1Gray = assertDefined(acoV1Decoded.swatches[3], 'ACO v1 gray').value;
            assert.strictEqual(acoV1Gray._tag, 'Gray');
            if (acoV1Gray._tag === 'Gray') {
                assert.closeTo(acoV1Gray.gray, 0.5, 1e-3, 'ACO v1 Gray');
            }

            const dtcgStandard = yield* Effect.fromResult(palette.toDtcg());
            assert.notInclude(dtcgStandard, '$extensions');
            const dtcgStandardDecoded = yield* Effect.fromResult(Palette.fromDtcg(dtcgStandard));
            assert.strictEqual(dtcgStandardDecoded.groups.length, 2);
            const dtcgStandardWarm = assertDefined(assertDefined(dtcgStandardDecoded.groups[0], 'DTCG brand').swatches[1], 'DTCG warm');
            assert.strictEqual(dtcgStandardWarm.name, 'Warm 太陽');
            assert.strictEqual(dtcgStandardWarm.value._tag, 'Color');
            if (dtcgStandardWarm.value._tag === 'Color') {
                assert.strictEqual(dtcgStandardWarm.value.color.space, spaces.Lab);
                assert.closeTo(dtcgStandardWarm.value.color.coords[0] ?? Number.NaN, 62.5, 1e-6, 'DTCG Lab L');
            }

            const extensionKey = 'com.example.swatch';
            const dtcgExtended = yield* Effect.fromResult(palette.toDtcg({ extensionKey }));
            const dtcgExtendedDecoded = yield* Effect.fromResult(Palette.fromDtcg(dtcgExtended, extensionKey));
            const dtcgExtWarm = assertDefined(assertDefined(dtcgExtendedDecoded.groups[0], 'DTCG ext brand').swatches[1], 'DTCG ext warm');
            assert.strictEqual(dtcgExtWarm.kind, 'spot');
            const dtcgExtCmyk = assertDefined(assertDefined(dtcgExtendedDecoded.groups[1], 'DTCG ext print').swatches[0], 'DTCG ext cyan').value;
            assert.strictEqual(dtcgExtCmyk._tag, 'Cmyk');
            if (dtcgExtCmyk._tag === 'Cmyk') {
                assert.closeTo(dtcgExtCmyk.c, 0.8, 1e-6, 'DTCG CMYK C');
            }

            assertCodecFailure(Palette.fromAse(aseBytes.subarray(0, 10)), 'ase');
            assertCodecFailure(Palette.fromAco(acoV2Bytes.subarray(0, 6)), 'aco');
            assertCodecFailure(Palette.fromDtcg('{ not valid json'), 'dtcg');
        }),
    );

    it.effect(
        'synthesizes, decodes, and extracts ICC v2.4 Display P3 profiles, runs device/buffer/soft-proof transforms, and mixes pigments via Kubelka-Munk',
        Effect.fnUntraced(function* () {
            const synthesized = yield* Effect.fromResult(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
            const { bytes } = yield* Schema.decodeUnknownEffect(IccProfile.fields.source.cases.Bytes)(synthesized.source);
            const headerView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            assert.strictEqual(headerView.getUint32(8, false), 0x02_40_00_00);
            assert.strictEqual(headerView.getUint32(36, false), 0x61_63_73_70);

            const decoded = yield* Effect.fromResult(IccProfile.decode(bytes));
            assert.deepStrictEqual(decoded.description, Option.some('Display P3'));
            assert.strictEqual(decoded.version.major, 2);
            assert.deepStrictEqual(decoded.header, { profileClass: 'mntr', dataSpace: 'RGB', pcs: 'XYZ' });

            const paddedContainer = new Uint8Array(16 + bytes.byteLength);
            paddedContainer.set(bytes, 16);
            const extracted = yield* Effect.fromResult(IccProfile.extract(paddedContainer));
            assert.deepStrictEqual(extracted.description, Option.some('Display P3'));

            const srgb = yield* Effect.fromResult(IccProfile.builtin('*sRGB'));
            const p3ToSrgb = yield* Effect.fromResult(IccTransform.create([extracted, srgb], { intent: 'relative', BPC: true, buildLut: true }));
            assert.strictEqual(p3ToSrgb.inputChannels, 3);

            const srgbRedInP3 = [0.91748756, 0.20028681, 0.13856059];
            const converted = yield* Effect.fromResult(p3ToSrgb.convertColor(srgbRedInP3));
            assert.closeTo(converted[0] ?? Number.NaN, 1, 0.01, 'ICC P3->sRGB R');
            assert.closeTo(converted[1] ?? Number.NaN, 0, 0.01, 'ICC P3->sRGB G');
            assert.closeTo(converted[2] ?? Number.NaN, 0, 0.01, 'ICC P3->sRGB B');

            const rgbaInput = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: new Uint8Array([234, 51, 35, 180]) });
            const rgbaOutput = yield* Effect.fromResult(p3ToSrgb.convertBuffer(rgbaInput));
            assert.instanceOf(rgbaOutput, Raster);
            assert.strictEqual(rgbaOutput.space, spaces.sRGB);
            assert.deepStrictEqual(rgbaOutput.channels, rgbaInput.channels);
            assert.strictEqual(rgbaOutput.data.length, 4);
            assert.isAtLeast(rgbaOutput.data[0] ?? 0, 250);
            assert.isAtMost(rgbaOutput.data[1] ?? 255, 8);
            assert.isAtMost(rgbaOutput.data[2] ?? 255, 8);
            assert.strictEqual(rgbaOutput.data[3], 180);

            const proofTransform = yield* Effect.fromResult(IccTransform.create([decoded, srgb, decoded], { intent: 'relative', proofingIntent: 'relative', BPC: true }));
            const proofedP3Red = yield* Effect.fromResult(proofTransform.convertColor([1, 0, 0]));
            assert.closeTo(proofedP3Red[0] ?? Number.NaN, 0.9175, 0.01, 'Soft-proofed P3 red R');
            assert.closeTo(proofedP3Red[1] ?? Number.NaN, 0.2003, 0.01, 'Soft-proofed P3 red G');
            assert.closeTo(proofedP3Red[2] ?? Number.NaN, 0.1386, 0.01, 'Soft-proofed P3 red B');

            const yellow = yield* Effect.fromResult(Color.parse('#ffff00'));
            const blue = yield* Effect.fromResult(Color.parse('#0000ff'));
            const mixed = (yield* Effect.fromResult(
                Pigment.mix([
                    [Pigment.fromColor(yellow), 1],
                    [Pigment.fromColor(blue), 1],
                ]),
            )).color();
            const mixedOklch = mixed.to(spaces.OKLCH);
            assert.isAtLeast(mixedOklch.coords[2] ?? 0, 120);
            assert.isAtMost(mixedOklch.coords[2] ?? 360, 160);
            assert.isAbove(mixedOklch.coords[1] ?? 0, 0.05);
        }),
    );

    it.effect(
        'derives contrast-verified ColorScheme CSS/palettes/tokens and supports backdrop compositing, contrast enforcement, and contrast-constrained palette matching',
        Effect.fnUntraced(function* () {
            const scheme = ColorScheme.default;
            assert.deepStrictEqual(scheme.verify(), []);

            const canvasToken = scheme.token('canvas');
            assert.strictEqual(canvasToken.role, 'canvas');
            assert.isTrue(canvasToken.adaptive);

            const layered = scheme.toCss({ layer: 'tokens' });
            assert.include(layered, '@property --color-canvas-light {');
            assert.include(layered, '@layer tokens {');
            assert.include(layered, '--color-foreground: light-dark(var(--color-foreground-light), var(--color-foreground-dark));');
            assert.include(layered, '@media (color-gamut: p3) {');
            assert.include(layered, 'color-scheme: light dark;');

            const schemePalette = scheme.toPalette('Default');
            assert.strictEqual(schemePalette.groups.length, 2);

            const samplePalette = [Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [0.5, 0.5, 0.5]), Color.of(spaces.sRGB, [0.85, 0.25, 0.15]), Color.of(spaces.sRGB, [0.15, 0.65, 0.9]), Color.of(spaces.sRGB, [1, 1, 1])] as const;

            const composited = Color.of(spaces.sRGB, [0, 0, 0], 0.5).compositeOver(Color.of(spaces.sRGB, [1, 1, 1]));
            assert.strictEqual(composited.alpha, 1);
            assert.closeTo(composited.coords[0] ?? Number.NaN, 0.5, 1e-6, 'compositeOver sRGB R');

            const ensuredFg = scheme.light.foreground.withContrast([scheme.light.panel], { level: { WCAG21: 4.5 } });
            assert.isAtLeast(ensuredFg.contrast(scheme.light.panel), 4.5);

            const darkPanelMatch = Array.headNonEmpty(scheme.dark.panel.nearest(samplePalette));
            const darkFgMatch = Array.headNonEmpty(scheme.dark.foreground.nearest(samplePalette, { background: darkPanelMatch.color, level: { WCAG21: 4.5 } }));
            assert.isAtLeast(darkFgMatch.color.contrast(darkPanelMatch.color), 4.5);

            const midGray = Color.of(spaces.sRGB, [0.5, 0.5, 0.5]);
            const impossible = Array.headNonEmpty(midGray.nearest(samplePalette, { background: midGray, level: { WCAG21: 10 } }));
            assert.isAbove(impossible.color.contrast(midGray), 3.5);
            yield* Effect.void;
        }),
    );
});
