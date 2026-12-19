import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { spaces } from 'colorjs.io/fn';
import { Array } from 'effect';
import { deviations } from '#/deviations';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHITE = Color.of(spaces.sRGB, [1, 1, 1]);
const BLACK = Color.of(spaces.sRGB, [0, 0, 0]);
const SAMPLE = Color.of(spaces.XYZ_D65, [0.5706, 0.4306, 0.3196]);

const AVERAGE = ViewingConditions.make({ white: Color.of(spaces.XYZ_D65, [0.9505, 1, 1.0888]), adapting: 31.83, background: 0.2, surround: 0.2, glare: 0, adaptation: { _tag: 'Partial' } });

// --- [TESTS] ---------------------------------------------------------------------------

describe(ViewingConditions, () => {
    it.each([
        { model: 'Cam16', surround: 0.2, adaptation: 'Partial', expected: [65.42828, 49.67956, 17.48659, 52.94309, 152.06985, 42.62473] },
        { model: 'Cam16', surround: 0.1, adaptation: 'Partial', expected: [69.5734, 46.01843, 17.38086, 46.40694, 183.33691, 39.48351] },
        { model: 'Cam16', surround: 0, adaptation: 'Partial', expected: [72.40703, 41.69566, 17.27371, 41.26164, 210.12695, 35.7746] },
        { model: 'Cam16', surround: 0.2, adaptation: 'Discounted', expected: [65.43403, 50.55506, 17.63464, 53.39514, 152.14057, 43.3759] },
        { model: 'Hellwig2022', surround: 0.2, adaptation: 'Partial', expected: [65.42828, 31.33003, 17.48659, 47.20048, 64.07694, 30.24462] },
        { model: 'Hellwig2022', surround: 0.1, adaptation: 'Partial', expected: [69.5734, 27.81986, 17.38086, 33.70277, 79.6585, 26.84712] },
        { model: 'Hellwig2022', surround: 0, adaptation: 'Partial', expected: [72.40703, 24.39333, 17.27371, 25.26687, 93.13596, 23.53255] },
    ] as const)('predicts the $model appearance colour-science does at surround ratio $surround under $adaptation adaptation', ({ model, surround, adaptation, expected }) => {
        const { J, C, h, s, Q, M } = ViewingConditions.make({ ...AVERAGE, surround, adaptation: { _tag: adaptation } }).correlates(SAMPLE, { _tag: model });
        assert.deepStrictEqual(deviations([J, C, h, s, Q, M], expected, 1e-4), []);
    });

    it('composes hue from the unique hues on either side of it', () => {
        assert.closeTo(AVERAGE.correlates(SAMPLE).H, 397.23482, 1e-4);
    });

    it.each(
        Array.cartesianWith(
            [
                { model: 'Cam16', J: 65.42828, C: 49.67956, h: 17.48659, s: 52.94309, Q: 152.06985, M: 42.62473 },
                { model: 'Hellwig2022', J: 65.42828, C: 31.33003, h: 17.48659, s: 47.20048, Q: 64.07694, M: 30.24462 },
            ] as const,
            ['JCh', 'QMH', 'Jsh'] as const,
            (correlates, given) => ({ ...correlates, given }),
        ),
    )('recovers a color from the $model $given values of colour-science', ({ model, given, J, C, h, s, Q, M }) => {
        const inputs = { JCh: { J, C, h }, QMH: { Q, M, H: 397.23482 }, Jsh: { J, s, h } };
        assert.deepStrictEqual(deviations(AVERAGE.toColor(inputs[given], { _tag: model }).coords, SAMPLE.coords, 1e-6), []);
    });

    it('measures the CAM16-UCS difference colour-science does', () => {
        assert.closeTo(AVERAGE.difference(SAMPLE, Color.of(spaces.XYZ_D65, [0.1901, 0.2, 0.2178])), 37.85648, 1e-4);
    });

    it('lifts black by its glare, which unseen takes away again', () => {
        const glared = ViewingConditions.make({ ...ViewingConditions.srgb, glare: 0.05 });
        assert.closeTo(glared.seen(BLACK).luminance(), 0.05 / 1.05, 1e-9);
        assert.closeTo(glared.seen(WHITE).luminance(), 1, 1e-9);
        assert.deepStrictEqual(deviations(glared.unseen(glared.seen(SAMPLE)).coords, SAMPLE.coords, 1e-9), []);
    });

    it('moves a color toward another by a visible distance', () => {
        const { srgb } = ViewingConditions;
        assert.closeTo(srgb.distance(BLACK, srgb.toward(BLACK, WHITE, 0.2)), 0.2, 1e-6);
    });

    it('washes a ground with the least ink that shows', () => {
        const { srgb } = ViewingConditions;
        assert.closeTo(srgb.distance(BLACK, srgb.wash(WHITE, 0.1, [BLACK]).compositeOver(BLACK)), 0.1, 1e-4);
    });
});
