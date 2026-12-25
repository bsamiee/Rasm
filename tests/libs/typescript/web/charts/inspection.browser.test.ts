import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { Effect, Number } from 'effect';
import { userEvent } from 'vitest/browser';
import { DonutCases } from '#/donut.cases';
import { drawChart } from '#/fixtures/drawn-chart';
import { HeatmapCases } from '#/heatmap.cases';
import { LineCases } from '#/line.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const march = 'Mar | Desktop 5,800 | Mobile 4,900 | Partner 4,000';

// --- [TESTS] ---------------------------------------------------------------------------

// --- [POINTER]

it.effect(
    'reads every series of the month under the pointer, and nothing once it leaves',
    Effect.fnUntraced(function* () {
        const { act, container, middle, point, tooltips } = yield* drawChart(StackedBarCases.sales);
        yield* point(middle('Mar'), 40);
        assert.deepStrictEqual(tooltips(), [march]);
        yield* act(() => userEvent.hover(container.querySelector('figcaption') ?? container));

        assert.deepStrictEqual(tooltips(), [null]);
    }),
);

it.effect.each([
    { reading: 'left to right', drawn: drawChart(StackedBarCases.sales) },
    { reading: 'right to left', drawn: drawChart(StackedBarCases.persian, { dir: 'rtl', lang: 'fa' }) },
])(
    'opens its tooltip beside the bar it reads at either end, $reading',
    Effect.fnUntraced(function* ({ drawn }) {
        const { container, marks, point, surface } = yield* drawn;
        const { left: origin } = surface.getBoundingClientRect();
        const tooltip = yield* Effect.fromNullishOr(container.querySelector('[data-chart-tooltip]'));
        const gaps = yield* Effect.forEach([marks()[0]?.x ?? 0, marks().at(-1)?.x ?? 0], (x) =>
            Effect.map(point(x, 60), () => {
                const { left, right } = tooltip.getBoundingClientRect();
                return Math.min(Math.abs(left - origin - x), Math.abs(right - origin - x));
            }),
        );

        assert.isAtMost(Number.ReducerMax.combineAll(gaps), 24);
    }),
);

it.effect(
    'marks each row of a tooltip in the color its legend shows',
    Effect.fnUntraced(function* () {
        const { container, point, surface } = yield* drawChart(LiveLineCases.dashed);
        yield* point(surface.clientWidth / 2, 60);
        const colors = (rows: string) => [...container.querySelectorAll(rows)].map((row) => getComputedStyle(row, '::before').backgroundColor);

        assert.lengthOf(new Set(colors('[data-chart-legend-item]')), 2);
        assert.deepStrictEqual(colors('[data-chart-tooltip] dl > div'), colors('[data-chart-legend-item]'));
    }),
);

it.effect(
    'reads the datum of a mark under the pointer and none far from every mark',
    Effect.fnUntraced(function* () {
        const { marks, point, surface, tooltips } = yield* drawChart(ScatterCases.few);
        const { x, y } = yield* Effect.fromNullishOr(marks()[5]);
        yield* point(x, y);
        assert.deepStrictEqual(tooltips(), ['9 | West 31.42']);
        yield* point(surface.clientWidth / 2, surface.clientHeight - 4);

        assert.deepStrictEqual(tooltips(), [null]);
    }),
);

it.effect(
    'keeps a pressed datum open until the next press',
    Effect.fnUntraced(function* () {
        const { middle, point, press, told, tooltips } = yield* drawChart(StackedBarCases.sales);
        yield* press(middle('Mar'), 60);
        yield* point(middle('Jun'), 60);
        assert.deepStrictEqual([tooltips(), told()], [[march], 'Selected 4000, 5800, 4900']);
        yield* press(middle('Jun'), 60);

        assert.deepStrictEqual(tooltips(), ['Jun | Desktop 7,000 | Mobile 6,100 | Partner 3,900']);
    }),
);

it.effect(
    'shows the same month in a chart that shares the cursor',
    Effect.fnUntraced(function* () {
        const { middle, point, tooltips } = yield* drawChart(StackedBarCases.shared);
        yield* point(middle('Mar'), 60);

        assert.deepStrictEqual(tooltips(), [march, march]);
    }),
);

// --- [KEYBOARD]

it.effect.each([
    { chart: 'bars', drawn: drawChart(StackedBarCases.sales), names: '{Home}{ArrowRight}{ArrowRight}', reading: 'Mar: Desktop 5,800, Mobile 4,900 and Partner 4,000' },
    { chart: 'bars', drawn: drawChart(StackedBarCases.sales), names: '{End}', reading: 'Jun: Desktop 7,000, Mobile 6,100 and Partner 3,900' },
    { chart: 'slices', drawn: drawChart(DonutCases.visits), names: '{End}', reading: 'Chrome: 6,400' },
    { chart: 'cells', drawn: drawChart(HeatmapCases.activity), names: '{Home}{ArrowRight}{ArrowDown}', reading: `${new Intl.DateTimeFormat('en-GB', { dateStyle: 'full', timeZone: 'UTC' }).format(Date.UTC(2026, 0, 9))}: 4 commits` },
    { chart: 'a line past its gap', drawn: drawChart(LineCases.gap), names: '{Home}{ArrowRight}{ArrowRight}', reading: '4 Mar 2026: 2' },
    { chart: 'a chart without data', drawn: drawChart(StackedBarCases.empty), names: '{End}', reading: 'No data' },
])(
    'speaks the datum $names reaches in $chart',
    Effect.fnUntraced(function* ({ drawn, names, reading }) {
        const { keys, surface } = yield* drawn;
        surface.focus();
        yield* keys(`{Escape}${names}`);

        assert.strictEqual(surface.getAttribute('aria-valuetext'), reading);
    }),
);

// --- [INTERVALS]

it.effect(
    'selects the months a drag crosses, moves that selection from inside it, and selects by keys',
    Effect.fnUntraced(function* () {
        const { drag, keys, middle, surface, told } = yield* drawChart(StackedBarCases.brushed);
        yield* drag(middle('Feb'), middle('Apr'), 60);
        assert.strictEqual(told(), 'Brushed Feb to Apr');
        yield* drag(middle('Mar'), middle('Apr'), 60);
        assert.strictEqual(told(), 'Brushed Mar to May');
        surface.focus();
        yield* keys('{Escape}{Home}{Shift>}{ArrowRight}{ArrowRight}{/Shift}{Enter}');

        assert.strictEqual(told(), 'Brushed Jan to Mar');
    }),
);

it.effect(
    'keeps the value under the pointer in place while it zooms',
    Effect.fnUntraced(function* () {
        const { act, container, middle, point, surface, ticks } = yield* drawChart(ScatterCases.symbols);
        const spot = middle('40');
        const { x, y } = surface.getBoundingClientRect();
        yield* point(spot, 60);
        yield* act(() => Promise.resolve(surface.dispatchEvent(new WheelEvent('wheel', { deltaY: -60, ctrlKey: true, bubbles: true, cancelable: true, clientX: x + spot, clientY: y + 60 }))));

        assert.notInclude(
            ticks('x').map(({ text }) => text),
            '0',
        );
        assert.approximately(middle('40'), spot, 1);
        assert.lengthOf(container.querySelectorAll('[data-chart-marks]'), 1);
    }),
);

// --- [LEGEND]

it.effect(
    'dims every other series while a legend entry is hovered, and reports a pressed one',
    Effect.fnUntraced(function* () {
        const { act, container, marks, told } = yield* drawChart(ScatterCases.few);
        const west = yield* Effect.fromNullishOr([...container.querySelectorAll('button')].find(({ textContent }) => textContent === 'West'));
        yield* act(() => userEvent.hover(west));
        assert.deepStrictEqual([...new Set(marks().map(({ series, opacity }) => `${series} ${opacity}`))], ['East 0.25', 'West null']);
        yield* act(() => userEvent.click(west));

        assert.strictEqual(told(), 'Toggled West');
    }),
);
