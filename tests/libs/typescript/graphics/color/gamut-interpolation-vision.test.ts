import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Interpolation } from '@rasm/color/interpolation';
import { Raster } from '@rasm/color/image/raster';
import { Deficiency } from '@rasm/color/vision/deficiency';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { MapToAdaptiveCuspL, MapToAdaptiveGray } from '@texel/color';
import { spaces } from 'colorjs.io/fn';
import { Array, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color gamut mapping, interpolation, viewing conditions, and CVD', () => {
    it('maps MapToAdaptiveGray toward L=0.5 and MapToAdaptiveCuspL toward cusp lightness (@texel/color patch)', () => {
        const yellowOog = Color.of(spaces.OKLCH, [0.72, 0.3, 109]);
        const srgbCuspL = Color.gamuts.sRGB.cusp(109).coords[0] ?? 0;
        assert.isAbove(srgbCuspL, 0.9, 'yellow sRGB cusp lightness sits near 0.97');

        const towardGray = yellowOog.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveGray }).to(spaces.OKLCH);
        const towardCusp = yellowOog.toGamut({ gamut: Color.gamuts.sRGB, method: MapToAdaptiveCuspL }).to(spaces.OKLCH);

        assert.isTrue(towardGray.inGamut(spaces.sRGB, 1e-4));
        assert.isTrue(towardCusp.inGamut(spaces.sRGB, 1e-4));
        assert.isBelow(towardGray.coords[0] ?? 1, 0.72, 'MapToAdaptiveGray pulls L toward 0.5');
        assert.isAbove(towardCusp.coords[0] ?? 0, 0.72, 'MapToAdaptiveCuspL pulls L toward cusp L');
        assert.isAbove(towardGray.coords[1] ?? 0, 0.1, 'preserves chromaticity');
        assert.isAbove(towardCusp.coords[1] ?? 0, 0.1, 'preserves chromaticity');
    });

    it('preserves hue and lightness when gamut mapping P3/Rec2020 into sRGB and round-trips Okhsl P3', () => {
        const p3Red = Color.of(spaces.P3, [1, 0, 0]);
        const rec2020Green = Color.of(spaces.REC_2020, [0, 1, 0]);

        const mappedRed = p3Red.toGamut({ space: spaces.sRGB, method: 'css' });
        const mappedGreen = rec2020Green.toGamut({ space: spaces.sRGB, method: 'raytrace' });

        assert.isTrue(mappedRed.inGamut(spaces.sRGB));
        assert.isTrue(mappedGreen.inGamut(spaces.sRGB));
        assert.isAbove(mappedRed.to(spaces.OKLCH).coords[1] ?? 0, 0.2, 'CSS gamut map keeps high red chroma');
        assert.isAbove(mappedGreen.to(spaces.OKLCH).coords[1] ?? 0, 0.2, 'raytrace gamut map keeps high green chroma');
        assert.closeTo(mappedRed.to(spaces.OKLCH).coords[2] ?? 0, p3Red.to(spaces.OKLCH).coords[2] ?? 0, 2, 'preserves hue');

        const okhslP3 = p3Red.to(Color.gamuts.P3.okhsl);
        assert.closeTo(okhslP3.coords[1] ?? Number.NaN, 1, 1e-3, 'P3 primary Okhsl saturation');
        const back = okhslP3.to(spaces.P3);
        assert.closeTo(back.coords[0] ?? Number.NaN, 1, 2e-3);
        assert.closeTo(back.coords[1] ?? Number.NaN, 0, 2e-3);
        assert.closeTo(back.coords[2] ?? Number.NaN, 0, 2e-3);
    });

    it('passes a 3-stop natural spline exactly through its middle knot (culori patch)', () => {
        const stops = [Color.of(spaces.sRGB, [0, 0.2, 0.8]), Color.of(spaces.sRGB, [0.5, 0.7, 0.3]), Color.of(spaces.sRGB, [1, 0.1, 0.9])] as const;
        const curve = Interpolation.curve(stops, Interpolation.cases.Spline.make({ curve: 'natural', space: spaces.sRGB }));
        const mid = curve(0.5);
        assert.closeTo(mid.coords[0] ?? Number.NaN, 0.5, 1e-6, 'natural spline midpoint R');
        assert.closeTo(mid.coords[1] ?? Number.NaN, 0.7, 1e-6, 'natural spline midpoint G');
        assert.closeTo(mid.coords[2] ?? Number.NaN, 0.3, 1e-6, 'natural spline midpoint B');
    });

    it.each(['basis', 'basisClosed', 'natural', 'naturalClosed', 'monotone', 'monotone2', 'monotoneClosed'] as const)(
        'evaluates %s spline curve across endpoints and interior with finite coords and unit alpha',
        (curveName) => {
            const stops = [Color.of(spaces.sRGB, [0.1, 0.2, 0.9], 0.4), Color.of(spaces.sRGB, [0.8, 0.4, 0.2], 0.8), Color.of(spaces.sRGB, [0.2, 0.9, 0.3], 1)] as const;
            const curve = Interpolation.curve(stops, Interpolation.cases.Spline.make({ curve: curveName, space: spaces.sRGB, premultiplied: true }));
            const samples = [0, 0.25, 0.5, 0.75, 1].map(curve);
            assert.isTrue(samples.every((color) => color.coords.every((c) => c !== null && Number.isFinite(c)) && (color.alpha ?? -1) >= 0 && (color.alpha ?? 2) <= 1));
        },
    );

    it('follows hue arc directions, pigment interpolation, and uniform deltaE sampling', () => {
        const red = Color.of(spaces.OKLCH, [0.6, 0.2, 350]);
        const yellow = Color.of(spaces.OKLCH, [0.6, 0.2, 50]);

        const shorter = Interpolation.curve([red, yellow], Interpolation.cases.Linear.make({ space: spaces.OKLCH, hue: 'shorter' }))(0.5);
        const longer = Interpolation.curve([red, yellow], Interpolation.cases.Linear.make({ space: spaces.OKLCH, hue: 'longer' }))(0.5);
        const increasing = Interpolation.curve([red, yellow], Interpolation.cases.Linear.make({ space: spaces.OKLCH, hue: 'increasing' }))(0.5);
        const decreasing = Interpolation.curve([red, yellow], Interpolation.cases.Linear.make({ space: spaces.OKLCH, hue: 'decreasing' }))(0.5);

        assert.closeTo(shorter.coords[2] ?? Number.NaN, 20, 1e-4, 'shorter 350->50 crosses 0 at 20');
        assert.closeTo(longer.coords[2] ?? Number.NaN, 200, 1e-4, 'longer 350->50 crosses 180 at 200');
        assert.closeTo(increasing.coords[2] ?? Number.NaN, 20, 1e-4, 'increasing 350->410 = 380 -> 20');
        assert.closeTo(decreasing.coords[2] ?? Number.NaN, 200, 1e-4, 'decreasing 350->50 = 200');

        const pigmentMid = Interpolation.curve([Color.of(spaces.sRGB, [1, 1, 0]), Color.of(spaces.sRGB, [0, 0, 1])], Interpolation.cases.Pigment.make({}))(0.5).to(spaces.OKLCH);
        assert.isAtLeast(pigmentMid.coords[2] ?? 0, 120);
        assert.isAtMost(pigmentMid.coords[2] ?? 360, 165);

        const sampled = Interpolation.sample([Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])], Interpolation.Sampling.cases.Count.make({ count: 5 }));
        assert.strictEqual(sampled.length, 5);
        const steps = Array.window(sampled, 2).map(([a, b]) => a.deltaE(b, 'OK'));
        assert.isBelow(Math.max(...steps) - Math.min(...steps), 0.01, 'uniform perceptual steps');

        const stepped = Interpolation.sample([Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1])], Interpolation.Sampling.cases.Step.make({ distance: 0.25 }));
        assert.isAtLeast(stepped.length, 5);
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
        const green = Color.of(spaces.sRGB, [0.25, 0.6, 0.15]);
        const gray = Color.of(spaces.sRGB, [0.5, 0.5, 0.5]);

        const cones = ['L', 'M', 'S'] as const;
        cones.forEach((cone) => {
            const dichromacy = Deficiency.cases.Dichromacy.make({ cone });
            const once = Deficiency.simulate(dichromacy, red);
            const twice = Deficiency.simulate(dichromacy, once);
            assert.closeTo(once.deltaE(twice, 'OK'), 0, 1e-4, `${cone} dichromacy idempotence`);
            assert.closeTo(Deficiency.simulate(dichromacy, gray).deltaE(gray, 'OK'), 0, 1e-4, `${cone} neutral invariance`);
        });

        const protanShifts = Deficiency.Severity.literals.map((severity) =>
            Deficiency.simulate(Deficiency.cases.Anomaly.make({ cone: 'L', severity }), red).deltaE(red, 'OK'),
        );
        assert.closeTo(Option.getOrThrow(Array.head(protanShifts)), 0, 1e-6, 'severity 0 is identity');
        assert.isTrue(
            Array.window(protanShifts, 2).every(([low, high]) => high >= low - 1e-6),
            'Machado protanomaly shifts monotonically with severity',
        );
        assert.isAbove(Option.getOrThrow(Array.last(protanShifts)), 0.1);

        const mono = Deficiency.simulate(Deficiency.cases.Monochromacy.make({}), red);
        assert.closeTo(mono.luminance(), red.luminance(), 1e-4, 'monochromacy preserves luminance');
        assert.closeTo(mono.to(spaces.OKLCH).coords[1] ?? 1, 0, 1e-4, 'monochromacy removes chroma');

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
        assert.notDeepStrictEqual([...simulatedRaster.data], [...raster.data]);
        assert.isAbove(green.deltaE(red, 'OK'), 0.1);
    });
});
