import { Buffer } from 'node:buffer';
import { assert, describe, it } from '@effect/vitest';
import { Aco } from '@rasm/color/aco';
import { Ase } from '@rasm/color/ase';
import { Color } from '@rasm/color/color';
import { Contrast } from '@rasm/color/contrast';
import { Dtcg } from '@rasm/color/dtcg';
import { Gamut } from '@rasm/color/gamut';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Mix } from '@rasm/color/mix';
import { Palette } from '@rasm/color/palette';
import { Pigment } from '@rasm/color/pigment';
import { Scale } from '@rasm/color/scale';
import { ColorScheme } from '@rasm/color/scheme';
import { Vision } from '@rasm/color/vision';
import conformance from 'color-space/conformance.json' with { type: 'json' };
import { Effect, Option, Order, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const clamp01 = Order.clamp(Order.Number)({ minimum: 0, maximum: 1 });

const approx = (actual: number, expected: number, tolerance: number, label: string) => {
    assert.isBelow(Math.abs(actual - expected), tolerance, `${label}: expected ${actual} to be within ${tolerance} of ${expected}`);
};

const findRow = (from: string, to: string, input: readonly number[]) => {
    const row = conformance.rows.find((entry) => entry.f === from && entry.t === to && entry.in.length === input.length && entry.in.every((value, index) => value === input[index]));
    assert.isDefined(row, `conformance.json missing row ${from} -> ${to} [${input.join(', ')}]`);
    return row;
};

const assertDefined = <A>(value: A | undefined, label: string): A => {
    assert.isDefined(value, label);
    return value;
};

const assertCodecFailure = (result: Result.Result<unknown, { readonly reason: { readonly _tag: string; readonly format?: string } }>, format: 'ase' | 'aco' | 'dtcg') => {
    assert.isTrue(Result.isFailure(result), `expected ${format} codec failure`);
    if (Result.isFailure(result)) {
        assert.strictEqual(result.failure.reason._tag, 'Codec');
        assert.strictEqual(result.failure.reason.format, format);
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/color', () => {
    it.effect(
        'parses CSS Color 4 strings and Color.FromInput, matches color-space conformance vectors, preserves immutability on gamut mapping, and computes P3 cusps and Okhsl',
        Effect.fnUntraced(function* () {
            const missingHue = yield* Effect.fromResult(Color.parse('oklch(65% 0.15 none)'));
            assert.strictEqual(missingHue.space, 'oklch');
            assert.isNull(missingHue.coords[2]);
            approx(missingHue.coords[0] ?? Number.NaN, 0.65, 1e-6, 'oklch L');
            approx(missingHue.coords[1] ?? Number.NaN, 0.15, 1e-6, 'oklch C');

            const fromCssInput = yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)('oklch(65% 0.15 270)'));
            const fromColorInput = yield* Effect.fromResult(Schema.decodeResult(Color.FromInput)(fromCssInput));
            assert.isTrue(fromColorInput.equals(fromCssInput));
            assert.isTrue(Result.isFailure(Schema.decodeResult(Color.FromInput)('not-a-color')));

            const rgbToLab = findRow('rgb', 'lab', [118, 84, 205]);
            const labFromHex = (yield* Effect.fromResult(Color.parse('#7654cd'))).to('lab');
            approx(labFromHex.coords[0] ?? Number.NaN, rgbToLab.out[0] ?? Number.NaN, 0.05, 'srgb->lab L');
            approx(labFromHex.coords[1] ?? Number.NaN, rgbToLab.out[1] ?? Number.NaN, 0.05, 'srgb->lab a');
            approx(labFromHex.coords[2] ?? Number.NaN, rgbToLab.out[2] ?? Number.NaN, 0.05, 'srgb->lab b');

            const rgbToP3 = findRow('rgb', 'p3', [255, 0, 0]);
            const p3FromRed = Color.of('srgb', [1, 0, 0]).to('p3');
            approx(p3FromRed.coords[0] ?? Number.NaN, rgbToP3.out[0] ?? Number.NaN, 1e-4, 'srgb->p3 R');
            approx(p3FromRed.coords[1] ?? Number.NaN, rgbToP3.out[1] ?? Number.NaN, 1e-4, 'srgb->p3 G');
            approx(p3FromRed.coords[2] ?? Number.NaN, rgbToP3.out[2] ?? Number.NaN, 1e-4, 'srgb->p3 B');

            const p3ToOklch = findRow('p3', 'oklch', [1, 1, 0]);
            const oklchFromP3Yellow = (yield* Effect.fromResult(Color.parse('color(display-p3 1 1 0)'))).to('oklch');
            approx(oklchFromP3Yellow.coords[0] ?? Number.NaN, p3ToOklch.out[0] ?? Number.NaN, 1e-3, 'p3->oklch L');
            approx(oklchFromP3Yellow.coords[1] ?? Number.NaN, p3ToOklch.out[1] ?? Number.NaN, 1e-3, 'p3->oklch C');
            approx(oklchFromP3Yellow.coords[2] ?? Number.NaN, p3ToOklch.out[2] ?? Number.NaN, 0.1, 'p3->oklch h');

            const oklchToP3 = findRow('oklch', 'p3', [0.65, 0.15, 270]);
            const p3FromOklch = fromCssInput.to('p3');
            approx(p3FromOklch.coords[0] ?? Number.NaN, oklchToP3.out[0] ?? Number.NaN, 1e-3, 'oklch->p3 R');
            approx(p3FromOklch.coords[1] ?? Number.NaN, oklchToP3.out[1] ?? Number.NaN, 1e-3, 'oklch->p3 G');
            approx(p3FromOklch.coords[2] ?? Number.NaN, oklchToP3.out[2] ?? Number.NaN, 1e-3, 'oklch->p3 B');

            const p3Red = Color.of('p3', [1, 0, 0]);
            const rec2020Green = yield* Effect.fromResult(Color.parse('color(rec2020 0 1 0)'));
            assert.isFalse(p3Red.inGamut('srgb'));
            assert.isFalse(rec2020Green.inGamut('srgb'));

            const mappedP3 = Gamut.map(p3Red, { space: 'srgb', method: 'css' });
            const mappedRec2020 = Gamut.map(rec2020Green, { space: 'srgb', method: 'raytrace' });
            assert.isTrue(mappedP3.inGamut('srgb'));
            assert.isTrue(mappedRec2020.inGamut('srgb'));
            assert.deepStrictEqual(p3Red.coords, [1, 0, 0]);
            assert.deepStrictEqual(rec2020Green.coords, [0, 1, 0]);

            const p3Cusp = Gamut.cusp(29, 'p3');
            const srgbCusp = Gamut.cusp(29, 'srgb');
            assert.isAbove(p3Cusp.c, srgbCusp.c);
            assert.isAbove(Gamut.maxChroma(0.65, 29, 'p3'), Gamut.maxChroma(0.65, 29, 'srgb'));

            const okhslP3 = p3Red.toOkhsl('p3');
            approx(okhslP3[1], 1, 1e-3, 'P3 primary Okhsl S');
            const roundTripped = Color.fromOkhsl(okhslP3, 'p3').to('p3');
            approx(roundTripped.coords[0] ?? Number.NaN, 1, 2e-3, 'Okhsl P3 roundtrip R');
            approx(roundTripped.coords[1] ?? Number.NaN, 0, 2e-3, 'Okhsl P3 roundtrip G');
            approx(roundTripped.coords[2] ?? Number.NaN, 0, 2e-3, 'Okhsl P3 roundtrip B');
        }),
    );

    it.effect(
        'computes alpha-composited WCAG and APCA contrast, solves target contrast in gamut, and simulates linear-RGB Brettel 1997 tritanopia',
        Effect.fnUntraced(function* () {
            const semiBlack = yield* Effect.fromResult(Color.parse('rgba(0, 0, 0, 0.5)'));
            const white = Color.of('srgb', [1, 1, 1]);
            const black = Color.of('srgb', [0, 0, 0]);

            const wcagHalf = Contrast.measure(semiBlack, white, 'wcag');
            approx(wcagHalf, 3.9767, 0.05, 'rgba(0,0,0,0.5) over #ffffff WCAG');

            const apcaDarkOnLight = Contrast.measure(semiBlack, white, 'apca');
            const apcaLightOnDark = Contrast.measure(white, black, 'apca');
            assert.isAbove(apcaDarkOnLight, 50);
            assert.isBelow(apcaLightOnDark, -100);

            const seed = Color.of('srgb', [0.45, 0.58, 0.92]);
            const solved = Option.getOrThrow(Contrast.solve(seed, white, { target: 7, algorithm: 'wcag', space: 'srgb' }));
            assert.isAtLeast(Contrast.measure(solved, white, 'wcag'), 7);
            assert.isTrue(solved.inGamut('srgb'));

            const sample = Color.of('srgb', [0.2, 0.7, 0.95]);
            const linearCoords = sample.to('srgb-linear').coords;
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
            const simulatedLinear = Vision.simulate(sample, 'tritanopia', { severity: 1 }).to('srgb-linear').coords;
            approx(simulatedLinear[0] ?? Number.NaN, expectedLinear[0] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear R');
            approx(simulatedLinear[1] ?? Number.NaN, expectedLinear[1] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear G');
            approx(simulatedLinear[2] ?? Number.NaN, expectedLinear[2] ?? Number.NaN, 1e-4, 'Brettel tritanopia linear B');

            const gammaMachado = [1.255528 * 0.2 - 0.076749 * 0.7 - 0.178779 * 0.95, -0.078411 * 0.2 + 0.930809 * 0.7 + 0.147602 * 0.95, 0.004733 * 0.2 + 0.691367 * 0.7 + 0.3039 * 0.95];
            const simulatedSrgb = Vision.simulate(sample, 'tritanopia', { severity: 1 }).to('srgb').coords;
            const maxDiff = Math.max(Math.abs((simulatedSrgb[0] ?? 0) - (gammaMachado[0] ?? 0)), Math.abs((simulatedSrgb[1] ?? 0) - (gammaMachado[1] ?? 0)), Math.abs((simulatedSrgb[2] ?? 0) - (gammaMachado[2] ?? 0)));
            assert.isAbove(maxDiff, 0.05);

            const halfSimulated = Vision.simulate(sample, 'protanopia', { severity: 0.55 });
            const lowerStep = Vision.simulate(sample, 'protanopia', { severity: 0.5 });
            const upperStep = Vision.simulate(sample, 'protanopia', { severity: 0.6 });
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
                        swatches: [Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of('srgb', [0.85, 0.25, 0.15]) }, kind: 'global' }), Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of('lab', [62.5, 34.25, -21.5]) }, kind: 'spot' })],
                    }),
                    Palette.Group.make({
                        name: 'Print',
                        swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, kind: 'process' }), Palette.Swatch.make({ name: 'Neutral 50', value: { _tag: 'Gray', gray: 0.5 }, kind: 'process' })],
                    }),
                ],
                swatches: [],
            });

            const aseBytes = yield* Effect.fromResult(Ase.encode(palette));
            const labTagOffset = Buffer.from(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).indexOf('LAB ');
            assert.isAtLeast(labTagOffset, 0, 'ASE LAB tag');
            const aseLabL = new DataView(aseBytes.buffer, aseBytes.byteOffset, aseBytes.byteLength).getFloat32(labTagOffset + 4, false);
            approx(aseLabL, 0.625, 1e-6, 'ASE wire L in [0, 1]');

            const aseDecoded = yield* Effect.fromResult(Ase.decode(aseBytes));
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
                assert.strictEqual(warmSwatch.value.color.space, 'lab');
                approx(warmSwatch.value.color.coords[0] ?? Number.NaN, 62.5, 1e-4, 'ASE roundtrip Lab L');
                approx(warmSwatch.value.color.coords[1] ?? Number.NaN, 34.25, 1e-4, 'ASE roundtrip Lab a');
                approx(warmSwatch.value.color.coords[2] ?? Number.NaN, -21.5, 1e-4, 'ASE roundtrip Lab b');
            }
            assert.strictEqual(cyanSwatch.value._tag, 'Cmyk');
            if (cyanSwatch.value._tag === 'Cmyk') {
                approx(cyanSwatch.value.c, 0.8, 1e-5, 'ASE CMYK C');
                approx(cyanSwatch.value.k, 0.2, 1e-5, 'ASE CMYK K');
            }

            const acoV2Bytes = yield* Effect.fromResult(Aco.encode(palette, { version: 2 }));
            const acoView = new DataView(acoV2Bytes.buffer, acoV2Bytes.byteOffset, acoV2Bytes.byteLength);
            const cmykEntryOffset = 4 + 2 * 10;
            assert.strictEqual(acoView.getUint16(cmykEntryOffset, false), 2);
            assert.strictEqual(acoView.getUint16(cmykEntryOffset + 2, false), Math.round((1 - 0.8) * 65_535));

            const acoV2Decoded = yield* Effect.fromResult(Aco.decode(acoV2Bytes));
            assert.strictEqual(acoV2Decoded.swatches.length, 4);
            assert.strictEqual(assertDefined(acoV2Decoded.swatches[1], 'ACO v2 warm').name, 'Warm 太陽');
            const acoCmyk = assertDefined(acoV2Decoded.swatches[2], 'ACO v2 cyan').value;
            assert.strictEqual(acoCmyk._tag, 'Cmyk');
            if (acoCmyk._tag === 'Cmyk') {
                approx(acoCmyk.c, 0.8, 1e-4, 'ACO v2 CMYK C');
                approx(acoCmyk.m, 0.1, 1e-4, 'ACO v2 CMYK M');
                approx(acoCmyk.k, 0.2, 1e-4, 'ACO v2 CMYK K');
            }

            const acoV1Bytes = yield* Effect.fromResult(Aco.encode(palette, { version: 1 }));
            const acoV1Decoded = yield* Effect.fromResult(Aco.decode(acoV1Bytes));
            assert.strictEqual(acoV1Decoded.swatches.length, 4);
            const acoV1Gray = assertDefined(acoV1Decoded.swatches[3], 'ACO v1 gray').value;
            assert.strictEqual(acoV1Gray._tag, 'Gray');
            if (acoV1Gray._tag === 'Gray') {
                approx(acoV1Gray.gray, 0.5, 1e-3, 'ACO v1 Gray');
            }

            const dtcgStandard = yield* Effect.fromResult(Dtcg.encode(palette));
            assert.notInclude(dtcgStandard, '$extensions');
            const dtcgStandardDecoded = yield* Effect.fromResult(Dtcg.decode(dtcgStandard));
            assert.strictEqual(dtcgStandardDecoded.groups.length, 2);
            const dtcgStandardWarm = assertDefined(assertDefined(dtcgStandardDecoded.groups[0], 'DTCG brand').swatches[1], 'DTCG warm');
            assert.strictEqual(dtcgStandardWarm.name, 'Warm 太陽');
            assert.strictEqual(dtcgStandardWarm.value._tag, 'Color');
            if (dtcgStandardWarm.value._tag === 'Color') {
                assert.strictEqual(dtcgStandardWarm.value.color.space, 'lab');
                approx(dtcgStandardWarm.value.color.coords[0] ?? Number.NaN, 62.5, 1e-6, 'DTCG Lab L');
            }

            const extensionKey = 'com.example.swatch';
            const dtcgExtended = yield* Effect.fromResult(Dtcg.encode(palette, { extensionKey }));
            const dtcgExtendedDecoded = yield* Effect.fromResult(Dtcg.decode(dtcgExtended, { extensionKey }));
            const dtcgExtWarm = assertDefined(assertDefined(dtcgExtendedDecoded.groups[0], 'DTCG ext brand').swatches[1], 'DTCG ext warm');
            assert.strictEqual(dtcgExtWarm.kind, 'spot');
            const dtcgExtCmyk = assertDefined(assertDefined(dtcgExtendedDecoded.groups[1], 'DTCG ext print').swatches[0], 'DTCG ext cyan').value;
            assert.strictEqual(dtcgExtCmyk._tag, 'Cmyk');
            if (dtcgExtCmyk._tag === 'Cmyk') {
                approx(dtcgExtCmyk.c, 0.8, 1e-6, 'DTCG CMYK C');
            }

            assertCodecFailure(Ase.decode(aseBytes.subarray(0, 10)), 'ase');
            assertCodecFailure(Aco.decode(acoV2Bytes.subarray(0, 6)), 'aco');
            assertCodecFailure(Dtcg.decode('{ not valid json'), 'dtcg');
        }),
    );

    it.effect(
        'synthesizes, decodes, and extracts ICC v2.4 Display P3 profiles, runs device/buffer/soft-proof transforms, and mixes pigments via Kubelka-Munk',
        Effect.fnUntraced(function* () {
            const synthesized = yield* Effect.fromResult(IccProfile.synthesize('p3', { description: 'Display P3' }));
            assert.isTrue(Option.isSome(synthesized.bytes));
            const bytes = Option.getOrThrow(synthesized.bytes);
            const headerView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            assert.strictEqual(headerView.getUint32(8, false), 0x02_40_00_00);
            assert.strictEqual(headerView.getUint32(36, false), 0x61_63_73_70);

            const decoded = yield* Effect.fromResult(IccProfile.decode(bytes));
            assert.strictEqual(decoded.name, 'Display P3');
            assert.strictEqual(decoded.versionMajor, 2);
            assert.strictEqual(decoded.colorSpace, 'RGB');
            assert.strictEqual(decoded.pcs, 'XYZ');
            assert.strictEqual(decoded.channels, 3);

            const paddedContainer = new Uint8Array(16 + bytes.byteLength);
            paddedContainer.set(bytes, 16);
            const extracted = yield* Effect.fromResult(IccProfile.extract(paddedContainer));
            assert.strictEqual(extracted.name, 'Display P3');

            const srgb = yield* Effect.fromResult(IccProfile.builtin('srgb'));
            const p3ToSrgb = yield* Effect.fromResult(IccTransform.create(extracted, srgb, { intent: 'relative', bpc: true, buildLut: true }));

            const srgbRedInP3 = [0.91748756, 0.20028681, 0.13856059];
            const converted = yield* Effect.fromResult(p3ToSrgb.convertColor(srgbRedInP3));
            approx(converted[0] ?? Number.NaN, 1, 0.01, 'ICC P3->sRGB R');
            approx(converted[1] ?? Number.NaN, 0, 0.01, 'ICC P3->sRGB G');
            approx(converted[2] ?? Number.NaN, 0, 0.01, 'ICC P3->sRGB B');

            const rgbaInput = new Uint8Array([234, 51, 35, 180]);
            const rgbaOutput = yield* Effect.fromResult(p3ToSrgb.convertBuffer(rgbaInput, { inputHasAlpha: true, outputHasAlpha: true, preserveAlpha: true }));
            assert.strictEqual(rgbaOutput.length, 4);
            assert.isAtLeast(rgbaOutput[0] ?? 0, 250);
            assert.isAtMost(rgbaOutput[1] ?? 255, 8);
            assert.isAtMost(rgbaOutput[2] ?? 255, 8);
            assert.strictEqual(rgbaOutput[3], 180);

            const proofTransform = yield* Effect.fromResult(IccTransform.proof(decoded, srgb, decoded, { renderingIntent: 'relative', proofingIntent: 'relative', bpc: true }));
            const proofedP3Red = yield* Effect.fromResult(proofTransform.convertColor([1, 0, 0]));
            approx(proofedP3Red[0] ?? Number.NaN, 0.9175, 0.01, 'Soft-proofed P3 red R');
            approx(proofedP3Red[1] ?? Number.NaN, 0.2003, 0.01, 'Soft-proofed P3 red G');
            approx(proofedP3Red[2] ?? Number.NaN, 0.1386, 0.01, 'Soft-proofed P3 red B');

            const yellow = yield* Effect.fromResult(Color.parse('#ffff00'));
            const blue = yield* Effect.fromResult(Color.parse('#0000ff'));
            const mixed = Pigment.mix([
                [yellow, 0.5],
                [blue, 0.5],
            ]);
            const mixedOklch = mixed.to('oklch');
            assert.isAtLeast(mixedOklch.coords[2] ?? 0, 120);
            assert.isAtMost(mixedOklch.coords[2] ?? 360, 160);
            assert.isAbove(mixedOklch.coords[1] ?? 0, 0.05);
        }),
    );

    it.effect(
        'derives contrast-verified ColorScheme CSS/palettes/tokens and supports backdrop compositing, contrast enforcement, and contrast-constrained palette matching',
        Effect.fnUntraced(function* () {
            const scheme = ColorScheme.default;
            assert.isTrue(scheme.verify());
            assert.strictEqual(scheme.forMode('light'), scheme.light);
            assert.strictEqual(scheme.forMode('dark'), scheme.dark);

            const canvasToken = scheme.token('canvas');
            assert.strictEqual(canvasToken.role, 'canvas');
            assert.isTrue(canvasToken.adaptive);
            assert.strictEqual(canvasToken.lightHex, scheme.light.canvas.toHex({ collapse: false }));
            assert.strictEqual(canvasToken.darkHex, scheme.dark.canvas.toHex({ collapse: false }));

            const vars = scheme.toCssVariables();
            assert.include(vars['--color-canvas'] ?? '', 'light-dark(');
            assert.include(vars['--color-accent'] ?? '', 'deg');

            const layered = scheme.toCss({ layer: 'tokens' });
            assert.isTrue(layered.startsWith('@layer tokens {'));
            assert.include(layered, '--color-foreground:');
            assert.include(layered, 'color-scheme: light dark;');

            const schemePalette = scheme.toPalette('Default');
            assert.strictEqual(schemePalette.groups.length, 2);

            const samplePalette = [Color.of('srgb', [0, 0, 0]), Color.of('srgb', [0.5, 0.5, 0.5]), Color.of('srgb', [0.85, 0.25, 0.15]), Color.of('srgb', [0.15, 0.65, 0.9]), Color.of('srgb', [1, 1, 1])] as const;

            const composited = Mix.compositeOver(Color.of('srgb', [0, 0, 0], 0.5), Color.of('srgb', [1, 1, 1]));
            assert.strictEqual(composited.alpha, 1);
            approx(composited.coords[0] ?? Number.NaN, 0.5, 1e-6, 'compositeOver sRGB R');

            const ensuredFg = Contrast.ensure(scheme.light.foreground, scheme.light.panel, { target: 4.5, algorithm: 'wcag', space: 'srgb' });
            assert.isAtLeast(Contrast.measure(ensuredFg, scheme.light.panel, 'wcag'), 4.5);

            const darkPanelMatch = Scale.match(samplePalette, scheme.dark.panel);
            const darkFgMatch = Scale.match(samplePalette, scheme.dark.foreground, { background: darkPanelMatch.color, minContrast: 4.5 });
            assert.isAtLeast(Contrast.measure(darkFgMatch.color, darkPanelMatch.color, 'wcag'), 4.5);

            const midGray = Color.of('srgb', [0.5, 0.5, 0.5]);
            const impossible = Scale.match(samplePalette, midGray, { background: midGray, minContrast: 10 });
            assert.isAbove(Contrast.measure(impossible.color, midGray, 'wcag'), 3.5);
            yield* Effect.void;
        }),
    );
});
