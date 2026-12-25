import { assert, it } from '@effect/vitest';
import { packedScale } from '@rasm/web-charts/packed-scale';
import { Array, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 2000 }));

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('stands bars side by side in the middle of their band, no thicker than stated and no gap wider than a bar', { width: Length, gap: Length, maximum: Length, count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 12 })) }, ({ width, gap, maximum, count }) => {
    const names = Array.makeBy(count, String);
    const scale = packedScale({ gap, maximum }).copy().domain(names).range([0, width]);
    const starts = names.map((name) => scale(name) ?? Number.NaN);
    const thickness = scale.bandwidth();
    const [first = Number.NaN] = starts;
    const between = Array.zip(starts, starts.slice(1)).map(([before, after]) => after - before - thickness);

    assert.isAtMost(thickness, maximum + 1e-6);
    between.forEach((space) => assert.approximately(space, Math.min(gap, width / (2 * count - 1)), 1e-6));
    assert.approximately(first, width - ((starts.at(-1) ?? 0) + thickness), 1e-6);
    assert.isAtLeast(first, -1e-6);
    between.forEach((space) => assert.isAtLeast(thickness + 1e-6, Math.min(maximum, space)));
});
