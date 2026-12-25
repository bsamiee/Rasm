import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, DateTime, Effect, Number } from 'effect';
import { TestClock } from 'effect/testing';
import { drawChart } from '#/fixtures/drawn-chart';
import { samples } from '#/fixtures/samples';
import { HistogramCases } from '#/histogram.cases';
import { LineCases } from '#/line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const rising = { ticks: 4, rows: [0, 4].map((level) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 3, day: 1 + level })), level })) };

const NOWHERE = { x: 0, left: 0, right: 0, top: 0, bottom: 0 };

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

it.effect.each([
    {
        shape: 'bars from zero, gains up and losses down',
        opened: drawChart(StackedBarCases.empty).pipe(
            Effect.tap(({ root }) =>
                Effect.sync(() =>
                    root.send({
                        _tag: 'Supplied',
                        data: [
                            { month: 'Jan', channel: 'Desktop', revenue: 4000 },
                            { month: 'Feb', channel: 'Desktop', revenue: -4000 },
                        ],
                    }),
                ),
            ),
        ),
        spots: ([gain = NOWHERE, loss = NOWHERE]: readonly (typeof NOWHERE)[]) => ({
            early: [
                { x: gain.x, y: gain.bottom - 8 },
                { x: loss.x, y: loss.top + 8 },
            ],
            late: [
                { x: gain.x, y: gain.top + 8 },
                { x: loss.x, y: loss.bottom - 8 },
            ],
        }),
    },
    {
        shape: 'a line from its first day',
        opened: drawChart(LineCases.empty).pipe(Effect.tap(({ root }) => Effect.sync(() => root.send({ _tag: 'Supplied', data: rising })))),
        spots: ([line = NOWHERE]: readonly (typeof NOWHERE)[]) => {
            const along = (share: number) => ({ x: line.left + share * (line.right - line.left), y: line.bottom + share * (line.top - line.bottom) });
            return { early: [along(0.05)], late: [along(0.95)] };
        },
    },
])(
    'opens rows that arrive later: $shape',
    Effect.fnUntraced(function* ({ opened, spots }) {
        const { act, container, marks, surface } = yield* opened;
        yield* act(() => vi.waitFor(() => assert.isNotEmpty(marks())));
        yield* animationsOf(container).seek({ elapsed: '40 millis' });
        const opening = yield* pixelsOf(surface);
        yield* animationsOf(container).seek({ progress: 1 });
        const whole = yield* pixelsOf(surface);
        const { early, late } = spots(marks());
        const changed = ({ x, y }: { readonly x: number; readonly y: number }) => Array.zipWith(opening.at(x, y), whole.at(x, y), (one, other) => Math.abs(one - other) > 40).some(Boolean);

        assert.deepStrictEqual([early.map(changed), late.map(changed)], [early.map(() => false), late.map(() => true)]);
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
    'breaks a line where a value is missing, and shows a reading that stands alone',
    Effect.fnUntraced(function* () {
        const { marks, surface, valueAt } = yield* drawChart(LineCases.gap);
        const [, alone] = marks().filter(({ tag }) => tag === 'path');
        const { x, y } = yield* Effect.fromNullishOr(alone);
        const pixels = yield* pixelsOf(surface);

        assert.strictEqual(marks().filter(({ tag }) => tag === 'path').length, 3);
        assert.approximately(valueAt('y', y), 2, 0.05);
        assert.notDeepEqual(pixels.at(x, y), pixels.at(x, y - 12));
    }),
);

it.effect(
    'gives samples that are all equal a bar a person can see',
    Effect.fnUntraced(function* () {
        const { marks } = yield* drawChart(HistogramCases.equal);
        const widths = marks().map(({ width }) => width);

        assert.isAbove(Number.ReducerMax.combineAll(widths), 20);
    }),
);

it.effect(
    'draws marks over the element budget as SVG where a browser gives no canvas',
    Effect.fnUntraced(function* () {
        yield* Effect.acquireRelease(
            Effect.sync(() => vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue(null)),
            (refused) => Effect.sync(() => refused.mockRestore()),
        );
        const { act, marks } = yield* drawChart(ScatterCases.fewOnCanvas);

        yield* act(() => vi.waitFor(() => assert.lengthOf(marks(), 12)));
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
