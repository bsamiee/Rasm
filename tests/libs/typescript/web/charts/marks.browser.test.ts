import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, Effect } from 'effect';
import { TestClock } from 'effect/testing';
import { drawChart } from '#/fixtures/drawn-chart';
import { samples } from '#/fixtures/samples';
import { LineCases } from '#/line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { reading: 'left to right', drawn: drawChart(ScatterCases.symbols) },
    { reading: 'right to left', drawn: drawChart(ScatterCases.persian, { dir: 'rtl', lang: 'fa' }) },
])(
    'draws each datum where its axes read its value, $reading',
    Effect.fnUntraced(function* ({ drawn }) {
        const { marks, valueAt } = yield* drawn;
        const rows = samples(60);

        assert.strictEqual(marks().length, rows.length);
        Array.zip(marks(), rows).forEach(([{ series, x, y }, { load, latency, region }]) => {
            assert.strictEqual(series, region);
            assert.approximately(valueAt('x', x), load, 0.2);
            assert.approximately(valueAt('y', y), latency, 0.6);
        });
    }),
);

it.effect(
    'stacks each month to the sum its axis reads',
    Effect.fnUntraced(function* () {
        const { marks, valueAt } = yield* drawChart(StackedBarCases.sales);
        const { top, bottom } = yield* Effect.fromNullishOr(marks().filter(({ series }) => series === 'Mobile')[2]);

        assert.approximately(valueAt('y', bottom), 5.8, 0.06);
        assert.approximately(valueAt('y', top), 5.8 + 4.9, 0.06);
    }),
);

it.effect(
    'places marks with their axes at a new width, and fades the old ones out for new data',
    Effect.fnUntraced(function* () {
        const { act, container, marks, root, ticks } = yield* drawChart(ScatterCases.few);
        const fading = () => container.getAnimations({ subtree: true }).length;
        const before = ticks('x').at(-1)?.x ?? 0;
        yield* act(() => {
            container.style.inlineSize = '500px';
            return vi.waitFor(() => assert.isBelow(ticks('x').at(-1)?.x ?? 0, before));
        });
        assert.strictEqual(fading(), 0);
        yield* act(() => {
            root.send({ _tag: 'Supplied', data: { rows: samples(9) } });
            return vi.waitFor(() => assert.strictEqual(fading(), 2));
        });
        assert.strictEqual(marks().length, 12 + 9);
        yield* animationsOf(container).finish;
        yield* TestClock.adjust('250 millis');
        yield* act(() => vi.waitFor(() => assert.strictEqual(marks().length, 9)));

        assert.strictEqual(fading(), 0);
    }),
);

it.effect(
    'fades from rest alone, so each change of a quick run stands at full strength',
    Effect.fnUntraced(function* () {
        const { act, container, marks, root } = yield* drawChart(ScatterCases.few);
        const supply = (count: number) =>
            Effect.sync(() => {
                root.send({ _tag: 'Supplied', data: { rows: samples(count) } });
            });
        const groups = () => [...container.querySelectorAll('[data-chart-marks]')].map((group) => getComputedStyle(group).opacity);
        yield* supply(9);
        yield* act(() => vi.waitFor(() => assert.lengthOf(groups(), 2)));
        yield* Effect.forEach([8, 7], (count) =>
            Effect.gen(function* () {
                yield* supply(count);
                yield* act(() => Promise.resolve());
                assert.deepStrictEqual([marks().length, groups()], [count, ['1']]);
            }),
        );
        yield* TestClock.adjust('250 millis');
        yield* act(() => Promise.resolve());
        yield* supply(6);

        yield* act(() => vi.waitFor(() => assert.lengthOf(groups(), 2)));
    }),
);

it.effect(
    'breaks a line where a value is missing',
    Effect.fnUntraced(function* () {
        const { marks } = yield* drawChart(LineCases.gap);

        assert.strictEqual(marks().filter(({ tag }) => tag === 'path').length, 2);
    }),
);

it.effect(
    'paints marks over the element budget on a canvas as SVG shows them',
    Effect.fnUntraced(function* () {
        const vector = yield* drawChart(ScatterCases.few);
        const expected = yield* pixelsOf(vector.surface);
        const raster = yield* drawChart(ScatterCases.fewOnCanvas);
        yield* raster.act(() => vi.waitFor(() => assert.isNotNull(raster.container.querySelector('canvas'))));
        const shown = yield* pixelsOf(raster.surface);

        assert.deepStrictEqual([vector.marks().length, raster.marks().length], [12, 0]);
        vector
            .marks()
            .slice(1)
            .forEach(({ x, y }) => {
                Array.zip(shown.at(x, y), expected.at(x, y)).forEach(([channel, reference]) => assert.approximately(channel, reference, 12));
            });
    }),
);
