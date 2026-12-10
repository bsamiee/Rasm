import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { Interpolation } from '@rasm/color/interpolation';
import { Deficiency } from '@rasm/color/vision/deficiency';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { MapToAdaptiveCuspL, MapToAdaptiveGray } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { Array, Number, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const coord = (color: Color, index: 0 | 1 | 2): number => color.coords[index] ?? Number.Number.NaN;

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/color gamut mapping, interpolation, viewing conditions, and CVD', () => {
    it('maps MapToAdaptiveGray toward L=0.5 and MapToAdaptiveCuspL toward cusp lightness (@texel/color patch)', () => {
        const yellowOog = Color.of(spaces.OKLCH, [0.72, 0.3, 109]);
        assert.isAbove(coord(Color.gamuts.sRGB.cusp(109), 0), 0.9, 'yellow sRGB cusp lightness sits near 0.97');

        const towardGray = yellowOog.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveGray }).to(spaces.OKLCH);
        const towardCusp = yellowOog.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveCuspL }).to(spaces.OKLCH);

        assert.isTrue(towardGray.inGamut(spaces.sRGB, 1e-4));
        assert.isTrue(towardCusp.inGamut(spaces.sRGB, 1e-4));
        assert.isBelow(coord(towardGray, 0), 0.72, 'MapToAdaptiveGray pulls L toward 0.5');
        assert.isAbove(coord(towardCusp, 0), 0.72, 'MapToAdaptiveCuspL pulls L toward cusp L');
        assert.isAbove(coord(towardGray, 1), 0.1, 'preserves chromaticity');
        assert.isAbove(coord(towardCusp, 1), 0.1, 'preserves chromaticity');
    });

    it('preserves hue and lightness when gamut mapping P3/Rec2020 into sRGB and round-trips Okhsl P3', () => {
        const p3Red = Color.of(spaces.P3, [1, 0, 0]);
        const rec2020Green = Color.of(spaces.REC_2020, [0, 1, 0]);

        const mappedRed = p3Red.toGamut({ space: spaces.sRGB, method: 'css' });
        const mappedGreen = rec2020Green.toGamut({ space: spaces.sRGB, method: 'raytrace' });

        assert.isTrue(mappedRed.inGamut(spaces.sRGB));
        assert.isTrue(mappedGreen.inGamut(spaces.sRGB));
        assert.isAbove(coord(mappedRed.to(spaces.OKLCH), 1), 0.2, 'CSS gamut map keeps high red chroma');
        assert.isAbove(coord(mappedGreen.to(spaces.OKLCH), 1), 0.2, 'raytrace gamut map keeps high green chroma');
        assert.closeTo(coord(mappedRed.to(spaces.OKLCH), 2), coord(p3Red.to(spaces.OKLCH), 2), 2, 'preserves hue');

        const okhslP3 = p3Red.to(Color.gamuts.P3.okhsl);
        assert.closeTo(coord(okhslP3, 1), 1, 1e-3, 'P3 primary Okhsl saturation');
        const back = okhslP3.to(spaces.P3);
        assert.closeTo(coord(back, 0), 1, 2e-3);
        assert.closeTo(coord(back, 1), 0, 2e-3);
        assert.closeTo(coord(back, 2), 0, 2e-3);
    });

    it('passes a 3-stop natural spline exactly through its middle knot (culori patch)', () => {
        const stops = [Color.of(spaces.sRGB, [0, 0.2, 0.8]), Color.of(spaces.sRGB, [0.5, 0.7, 0.3]), Color.of(spaces.sRGB, [1, 0.1, 0.9])] as const;
        const curve = Interpolation.curve(stops, Interpolation.cases.Spline.make({ curve: 'natural', space: spaces.sRGB }));
        const mid = curve(0.5);
        assert.closeTo(coord(mid, 0), 0.5, 1e-6, 'natural spline midpoint R');
        assert.closeTo(coord(mid, 1), 0.7, 1e-6, 'natural spline midpoint G');
        assert.closeTo(coord(mid, 2), 0.3, 1e-6, 'natural spline midpoint B');
    });

    it('premultiplies alpha while interpolating transparent blue toward opaque red', () => {
        const transparentBlue = Color.of(spaces.sRGB, [0, 0, 1], 0);
        const opaqueRed = Color.of(spaces.sRGB, [1, 0, 0]);
        const middle = Interpolation.curve([transparentBlue, opaqueRed], Interpolation.cases.Linear.make({ space: spaces.sRGB, premultiplied: true }))(0.5);
        assert.deepStrictEqual(middle.coords, [1, 0, 0]);
        assert.strictEqual(middle.alpha, 0.5);
    });

    it.each([
        { hue: 'shorter', midpoint: 20 },
        { hue: 'longer', midpoint: 200 },
        { hue: 'increasing', midpoint: 20 },
        { hue: 'decreasing', midpoint: 200 },
        { hue: 'raw', midpoint: 200 },
    ] as const)('follows the $hue hue arc from 350 to 50 degrees', ({ hue, midpoint }) => {
        const red = Color.of(spaces.OKLCH, [0.6, 0.2, 350]);
        const yellow = Color.of(spaces.OKLCH, [0.6, 0.2, 50]);
        const middle = Interpolation.curve([red, yellow], Interpolation.cases.Linear.make({ space: spaces.OKLCH, hue }))(0.5);
        assert.closeTo(((coord(middle, 2) % 360) + 360) % 360, midpoint, 1e-4);
    });

    it('mixes yellow and blue pigments into green', () => {
        const pigmentMid = Interpolation.curve([Color.of(spaces.sRGB, [1, 1, 0]), Color.of(spaces.sRGB, [0, 0, 1])], Interpolation.cases.Pigment.make({}))(0.5).to(spaces.OKLCH);
        assert.isAtLeast(coord(pigmentMid, 2), 120);
        assert.isAtMost(coord(pigmentMid, 2), 165);
    });

    it('samples black to white in equal perceptual steps', () => {
        const sampled = Interpolation.sample([Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])], Interpolation.Sampling.cases.Count.make({ count: 5 }));
        assert.strictEqual(sampled.length, 5);
        const steps = Array.window(sampled, 2).map(([a, b]) => a.deltaE(b, 'OK'));
        assert.strictEqual(steps.length, 4);
        steps.forEach((step) => assert.closeTo(step, 0.25, 0.005));
        assert.closeTo(sampled[0].luminance(), 0, 1e-6);
        assert.closeTo(Array.lastNonEmpty(sampled).luminance(), 1, 1e-6);

        const stepped = Interpolation.sample([Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])], Interpolation.Sampling.cases.Step.make({ distance: 0.26 }));
        assert.strictEqual(stepped.length, 5);
        Array.window(stepped, 2).forEach(([a, b]) => assert.isAtMost(a.deltaE(b, 'OK'), 0.26));
    });

    it('runs Hellwig 2022 forward and inverse over arbitrary dark/dim/average CAM16 environments (color-space patch)', () => {
        const sample = Color.of(spaces.sRGB, [0.75, 0.35, 0.2]);
        const base = { white: Color.of(spaces.sRGB, [1, 1, 1]), luminance: 80, glare: 0.01 };
        const bg = Color.of(spaces.sRGB_Linear, [0.2, 0.2, 0.2]);
        const dark = ViewingConditions.of({ ...base, surround: 0 }, bg);
        const dim = ViewingConditions.of({ ...base, surround: 8 }, bg);
        const average = ViewingConditions.of({ ...base, surround: 25 }, bg);

        const darkCorr = dark.correlates(sample, { _tag: 'Hellwig2022' });
        const dimCorr = dim.correlates(sample, { _tag: 'Hellwig2022' });
        const avgCorr = average.correlates(sample, { _tag: 'Hellwig2022' });

        assert.isAbove(darkCorr.J, dimCorr.J, 'darker surround lifts perceived lightness J');
        assert.isAbove(dimCorr.J, avgCorr.J, 'dim surround lifts perceived lightness J over average');
        assert.isAbove(avgCorr.Q, 0);
        assert.isAbove(avgCorr.C, 0);
        assert.isAbove(avgCorr.M, 0);
        assert.isAbove(avgCorr.s, 0);
        assert.isAtLeast(avgCorr.H, 0);
        assert.isAtMost(avgCorr.H, 400);

        const fromJCh = dark.toColor({ J: darkCorr.J, C: darkCorr.C, h: darkCorr.h }, { _tag: 'Hellwig2022' }).to(spaces.sRGB);
        const fromQMH = dim.toColor({ Q: dimCorr.Q, M: dimCorr.M, H: dimCorr.H }, { _tag: 'Hellwig2022' }).to(spaces.sRGB);
        const fromJsh = average.toColor({ J: avgCorr.J, s: avgCorr.s, h: avgCorr.h }, { _tag: 'Hellwig2022' }).to(spaces.sRGB);

        assert.closeTo(fromJCh.deltaE(sample, 'OK'), 0, 1e-4, 'Hellwig2022 JCh inverse');
        assert.closeTo(fromQMH.deltaE(sample, 'OK'), 0, 1e-4, 'Hellwig2022 QMH inverse');
        assert.closeTo(fromJsh.deltaE(sample, 'OK'), 0, 1e-4, 'Hellwig2022 Jsh inverse');

        const cam16 = average.correlates(sample, { _tag: 'Cam16' });
        const camBack = average.toColor({ J: cam16.J, C: cam16.C, h: cam16.h }, { _tag: 'Cam16' });
        assert.closeTo(camBack.deltaE(sample, 'OK'), 0, 1e-4, 'CAM16 inverse');
        assert.closeTo(average.difference(sample, Color.of(spaces.sRGB, [0.2, 0.5, 0.8])), average.difference(Color.of(spaces.sRGB, [0.2, 0.5, 0.8]), sample), 1e-9);
    });

    it('simulates dichromacy idempotence, neutral invariance, monotonic Machado anomaly severity, monochromacy, daltonization, and confusability', () => {
        const red = Color.of(spaces.sRGB, [0.9, 0.15, 0.1]);
        const gray = Color.of(spaces.sRGB, [0.5, 0.5, 0.5]);

        const cones = ['L', 'M', 'S'] as const;
        cones.forEach((cone) => {
            const dichromacy = Deficiency.cases.Dichromacy.make({ cone });
            const once = Deficiency.simulate(dichromacy, red);
            const twice = Deficiency.simulate(dichromacy, once);
            assert.closeTo(once.deltaE(twice, 'OK'), 0, 1e-4, `${cone} dichromacy idempotence`);
            assert.closeTo(Deficiency.simulate(dichromacy, gray).deltaE(gray, 'OK'), 0, 1e-4, `${cone} neutral invariance`);
        });

        const protanShifts = Deficiency.Severity.literals.map((severity) => Deficiency.simulate(Deficiency.cases.Anomaly.make({ cone: 'L', severity }), red).deltaE(red, 'OK'));
        assert.closeTo(Option.getOrThrow(Array.head(protanShifts)), 0, 1e-6, 'severity 0 is identity');
        assert.isTrue(
            Array.window(protanShifts, 2).every(([low, high]) => high >= low - 1e-6),
            'Machado protanomaly shifts monotonically with severity',
        );
        assert.isAbove(Option.getOrThrow(Array.last(protanShifts)), 0.1);

        const mono = Deficiency.simulate(Deficiency.cases.Monochromacy.make({}), red);
        assert.closeTo(mono.luminance(), red.luminance(), 1e-4, 'monochromacy preserves luminance');
        assert.closeTo(coord(mono.to(spaces.OKLCH), 1), 0, 1e-4, 'monochromacy removes chroma');

        const daltonized = Deficiency.daltonize(Deficiency.cases.Dichromacy.make({ cone: 'L' }), red);
        assert.isAbove(daltonized.deltaE(red, 'OK'), 0.05);

        const olive = Color.of(spaces.sRGB, [0.55, 0.52, 0.15]);
        const rust = Color.of(spaces.sRGB, [0.62, 0.48, 0.15]);
        assert.isTrue(Deficiency.isConfusable(olive, rust, { deficiencies: [Deficiency.cases.Dichromacy.make({ cone: 'M' })], distance: { method: 'OK', minimum: 0.05 } }));
        assert.isFalse(Deficiency.isConfusable(Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])));

        const raster = Raster.make({
            width: 1,
            height: 1,
            space: spaces.sRGB,
            channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
            data: new Uint8Array([230, 40, 30]),
        });
        const simulatedRaster = Deficiency.simulate(Deficiency.cases.Dichromacy.make({ cone: 'L' }), raster);
        assert.strictEqual(simulatedRaster.space, spaces.sRGB);
        assert.notDeepEqual([...simulatedRaster.data], [...raster.data]);
        const simulatedColor = Deficiency.simulate(Deficiency.cases.Dichromacy.make({ cone: 'L' }), Color.of(spaces.sRGB, [230 / 255, 40 / 255, 30 / 255]));
        Array.zip(simulatedRaster.data, simulatedColor.coords).forEach(([got, want]) => assert.closeTo(got, Math.round(Option.fromNullOr(want).pipe(Option.getOrThrow, Number.clamp({ minimum: 0, maximum: 1 })) * 255), 1));
    });
});
