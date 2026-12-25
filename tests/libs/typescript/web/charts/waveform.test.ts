import { assert, it } from '@effect/vitest';
import { Waveform } from '@rasm/web-charts/waveform';
import { Number, Predicate, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const strokesOf = (path: string) =>
    path
        .split('M')
        .slice(1)
        .map((stroke) => stroke.split(/[ V]/v).map(globalThis.Number))
        .map(([x = 0, top = 0, bottom = 0]) => ({ x, top, bottom }));

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'reaches from the lowest to the highest sample under each bar, wherever its window stands',
    {
        samples: Schema.Array(Schema.NullOr(Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1 })))).check(Schema.isMinLength(64), Schema.isMaxLength(2000)),
        width: Schema.Literals([20, 200, 2000]),
        shift: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 0.5 })),
        share: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.5 })),
    },
    ({ samples, width, shift, share }) => {
        const first = Math.floor(shift * samples.length);
        const end = first + Math.ceil(share * samples.length);
        const { peaks, strokeWidth } = new Waveform(Float32Array.from(samples, (sample) => sample ?? globalThis.Number.NaN)).draw({ width, height: 1000, first, end });
        const pitch = (strokeWidth * 4) / 3;
        const span = (pitch * (end - first)) / width;

        strokesOf(peaks).forEach(({ x, top, bottom }) => {
            const start = Math.round((x * (end - first)) / width + first - span / 2);
            const held = samples.slice(Math.max(0, start), start + Math.round(span)).filter(Predicate.isNotNull);
            const high = 500 * (1 - Number.ReducerMax.combineAll(held));
            const low = 500 * (1 - Number.ReducerMin.combineAll(held));
            const reach = Math.max(strokeWidth, low - high) / 2;
            assert.approximately(top, (low + high) / 2 - reach, 0.02);
            assert.approximately(bottom, (low + high) / 2 + reach, 0.02);
        });
    },
);
