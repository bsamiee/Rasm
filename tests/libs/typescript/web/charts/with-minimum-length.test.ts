import { assert, it } from '@effect/vitest';
import { withMinimumLength } from '@rasm/web-charts/with-minimum-length';
import { barX, barY } from '@tanstack/charts/bar';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { createChartScene, defineChart } from '@tanstack/charts/scene';
import { Array, Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const endsOf = (values: readonly number[], { isLying, reverse, least }: { readonly isLying: boolean; readonly reverse: boolean; readonly least?: number }) => {
    const rows = values.map((value, index) => ({ city: 'Bern', value, part: `${index}` }));
    const measure = { scale: scaleLinear().domain([-2000, 2000]), reverse } as const;
    const category = { scale: () => scaleBand<string>() } as const;
    const drawn = <Mark extends Parameters<typeof withMinimumLength>[0]>(mark: Mark) => (least === undefined ? mark : withMinimumLength(mark, { least }));
    const scene = isLying
        ? createChartScene(defineChart({ marks: [drawn(barX(rows, { y: 'city', x: 'value', color: 'part' }))], scales: { x: measure, y: category } }), { width: 800, height: 800 })
        : createChartScene(defineChart({ marks: [drawn(barY(rows, { x: 'city', y: 'value', color: 'part' }))], scales: { x: category, y: measure } }), { width: 800, height: 800 });
    const axis = isLying ? 'x' : 'y';
    const zero = scene.scales[axis]?.map(0) ?? 0;
    const forward = (scene.scales[axis]?.map(1) ?? 0) - zero;
    return scene.points.map((point) => ({ value: values[point.datumIndex] ?? 0, end: (point[axis] - zero) / Math.sign(forward) }));
};

const rangesOf = (change: typeof withMinimumLength) => {
    const rows = [
        { city: 'Bern', from: 10, to: 11 },
        { city: 'Bern', from: 60, to: 90 },
    ];
    return createChartScene(defineChart({ marks: [change(barY(rows, { x: 'city', y1: 'from', y2: 'to', key: 'from' }))], scales: { x: { scale: () => scaleBand<string>() }, y: { scale: scaleLinear().domain([0, 100]) } } }), { width: 400, height: 400 }).points.map(({ y }) => y);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'shows each part at its least length, and ends every stack where its sum stands',
    { values: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: -400, maximum: 400 }))).check(Schema.isMinLength(1), Schema.isMaxLength(5)), least: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 30 })), isLying: Schema.Boolean, reverse: Schema.Boolean },
    ({ values, least, isLying, reverse }) => {
        const settings = { isLying, reverse };
        const plain = endsOf(values, settings);
        const long = endsOf(values, { ...settings, least });
        [1, -1].forEach((sign) => {
            const side = (ends: typeof plain) =>
                Array.sortWith(
                    ends.flatMap(({ value, end }) => (Math.sign(value) === sign ? [end * sign] : [])),
                    (end) => end,
                    Number.Order,
                );
            const sizes = (ends: typeof plain) => side(ends).map((end, index, all) => end - (all[index - 1] ?? 0));
            const before = sizes(plain);
            const after = sizes(long);
            const whole = Number.sumAll(before);
            const floor = before.length === 1 ? least : Math.min(least, whole / Math.max(1, before.length));

            assert.lengthOf(after, before.length);
            assert.approximately(Number.sumAll(after), before.length === 1 ? Math.max(whole, least) : whole, 1e-6);
            after.forEach((size) => assert.isAtLeast(size, floor - 1e-6));
            const kept = Array.zip(before, after).filter(([, size]) => size > floor + 1e-6);
            Array.zip(kept, kept.slice(1)).forEach(([[one, grown], [other, taller]]) => assert.approximately(grown * other, taller * one, 1e-3));
        });
    },
);

it('lengthens each range by itself where bars of one column leave gaps', () => {
    const [low = 0, high = 0] = rangesOf((mark) => mark);
    const unit = (low - high) / (90 - 11);

    assert.deepStrictEqual(rangesOf((mark) => withMinimumLength(mark, { least: 20 })).map(Math.round), [low + unit - 20, high].map(Math.round));
});

it('draws a zero as a line on its foot, thinner than the least value', () => {
    const settings = { isLying: false, reverse: false, least: 4 };

    assert.deepStrictEqual(
        [[0], [1], [-1]].map((values) => endsOf(values, settings).map(({ end }) => Math.round(end))),
        [[1], [4], [-4]],
    );
});
