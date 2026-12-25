import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Effect, Number } from 'effect';
import { userEvent } from 'vitest/browser';
import { BarsCases } from '#/bars.cases';
import { CandlesCases } from '#/candles.cases';
import { DonutCases } from '#/donut.cases';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { FlowCases } from '#/flow.cases';
import { HeatmapCases } from '#/heatmap.cases';
import { HistogramCases } from '#/histogram.cases';
import { LineCases } from '#/line.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';
import { SunburstCases } from '#/sunburst.cases';
import { TreemapCases } from '#/treemap.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const march = 'Mar | Desktop €5,800 | Mobile €4,900 | Partner €4,000';

// --- [TESTS] ---------------------------------------------------------------------------

// --- [POINTER]

it.live(
    'reads every series of the month under the pointer, and nothing once it leaves',
    Effect.fnUntraced(function* () {
        const { act, container, middle, point, tooltips } = yield* drawChart(StackedBarCases.sales);
        yield* point(middle('Mar'), 40);
        assert.deepStrictEqual(tooltips(), [march]);
        yield* act(() => userEvent.hover(container.querySelector('figcaption') ?? container));

        assert.deepStrictEqual(tooltips(), [null]);
    }),
);

it.live(
    'names the same month in a viewport that is zoomed and turned, for the pointer and for its press',
    Effect.fnUntraced(function* () {
        const { act, container, middle, point, surface, tooltips } = yield* drawChart(StackedBarCases.sales);
        const { offsetWidth, offsetHeight } = surface;
        const june = { x: middle('Jun'), y: offsetHeight - 40 };
        yield* point(june.x, june.y);
        const upright = tooltips();
        yield* act(() => userEvent.hover(container.querySelector('figcaption') ?? container));
        const transform = 'rotate(30deg) scale(0.5)';
        container.style.transform = transform;
        const { left, right, top, bottom } = surface.getBoundingClientRect();
        const turned = new DOMMatrix(transform).transformPoint({ x: june.x - offsetWidth / 2, y: june.y - offsetHeight / 2 });
        const at = { x: (left + right) / 2 + turned.x, y: (top + bottom) / 2 + turned.y };
        yield* act(() => userEvent.pointer([{ coords: { x: at.x - 3, y: at.y } }, { coords: at }]));

        assert.match(upright[0] ?? '', /^Jun /v);
        assert.deepStrictEqual(tooltips(), upright);

        yield* act(() => userEvent.pointer([{ coords: at, keys: '[MouseLeft]' }, { coords: { x: at.x - 120, y: at.y } }]));

        assert.deepStrictEqual(tooltips(), upright);
    }),
);

it.live.each([
    { reading: 'left to right', drawn: drawChart(StackedBarCases.sales) },
    { reading: 'right to left', drawn: drawChart(StackedBarCases.persian, { dir: 'rtl', lang: 'fa' }) },
])(
    'opens its tooltip beside the bar it reads at either end, $reading',
    Effect.fnUntraced(function* ({ drawn }) {
        const { container, marks, point, surface } = yield* drawn;
        const { left: origin } = surface.getBoundingClientRect();
        const tooltip = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-tooltip]'));
        const gaps = yield* Effect.forEach([marks()[0]?.x ?? 0, marks().at(-1)?.x ?? 0], (x) =>
            Effect.map(point(x, 60), () => {
                const { left, right } = tooltip.getBoundingClientRect();
                return Math.min(Math.abs(left - origin - x), Math.abs(right - origin - x));
            }),
        );

        assert.isAtMost(Number.ReducerMax.combineAll(gaps), 24);
    }),
);

it.live(
    'keeps its tooltip inside the plot of a narrow chart, at every month and height',
    Effect.fnUntraced(function* () {
        const { act, container, marks, point, surface, ticks } = yield* drawChart(StackedBarCases.sales);
        const tooltip = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-tooltip]'));
        yield* act(() => {
            container.style.inlineSize = '300px';
            return vi.waitFor(() => assert.isBelow(ticks('x').at(-1)?.x ?? 0, 300));
        });
        const spots = [marks()[0]?.x ?? 0, marks().at(-1)?.x ?? 0].flatMap((x) => [8, surface.clientHeight - 8].map((y) => ({ x, y })));
        const outside = yield* Effect.forEach(spots, ({ x, y }) =>
            point(x, y).pipe(
                Effect.andThen(animationsOf(container).finish),
                Effect.map(() => {
                    const plot = surface.getBoundingClientRect();
                    const { left, right, top, bottom } = tooltip.getBoundingClientRect();
                    return Math.max(plot.left - left, right - plot.right, plot.top - top, bottom - plot.bottom);
                }),
            ),
        );

        assert.isAtMost(Number.ReducerMax.combineAll(outside), 1);
    }),
);

it.live.each([
    { page: 'a page', drawn: drawChart(StackedBarCases.sales) },
    { page: 'a Persian page', drawn: drawChart(StackedBarCases.persian) },
])(
    'keeps its tooltip whole and at the plot inside a parent that clips and scrolls, on $page',
    Effect.fnUntraced(function* ({ drawn }) {
        const { act, container, marks, point, surface } = yield* drawn;
        const tooltip = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-tooltip]'));
        const visibleShare = Effect.callback<number>((resume) => {
            const observer = new IntersectionObserver(
                ([entry]) => {
                    observer.disconnect();
                    resume(Effect.succeed(entry?.intersectionRatio ?? 0));
                },
                { root: document },
            );
            observer.observe(tooltip);
        });
        yield* act(() => {
            Object.assign(container.style, { overflow: 'auto', blockSize: '120px' });
            container.scrollTop = surface.getBoundingClientRect().top - container.getBoundingClientRect().top;
            return Promise.resolve();
        });
        yield* point(marks()[0]?.x ?? 0, 100);
        yield* animationsOf(container).finish;
        const plot = surface.getBoundingClientRect();
        const { left, right, top, bottom } = tooltip.getBoundingClientRect();

        assert.isAtLeast(yield* visibleShare, 0.99);
        assert.isTrue(left >= plot.left - 1 && right <= plot.right + 1 && top >= plot.top - 1 && bottom <= plot.bottom + 1);
    }),
);

it.live(
    'draws the key of a series alike in the legend and in the tooltip',
    Effect.fnUntraced(function* () {
        const { container, point, surface } = yield* drawChart(LiveLineCases.dashed);
        yield* point(surface.clientWidth / 2, 60);
        const keys = (rows: string) => [...container.querySelectorAll(`${rows} > [part~=Chart-key]`)].map(({ innerHTML }) => innerHTML);

        assert.lengthOf(new Set(keys('[part~=Chart-legendItem]')), 2);
        assert.deepStrictEqual(keys('[part~=Chart-tooltip] dl > div'), keys('[part~=Chart-legendItem]'));
    }),
);

it.live(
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

it.live(
    'reads the slice under the pointer, and keeps a pressed one',
    Effect.fnUntraced(function* () {
        const { marks, point, press, tooltips } = yield* drawChart(DonutCases.visits);
        const [chrome, safari] = marks();
        const outer = yield* Effect.fromNullishOr(chrome);
        const small = yield* Effect.fromNullishOr(safari);
        yield* point(outer.x + outer.width / 2 - 8, outer.y);
        assert.deepStrictEqual(tooltips(), ['Chrome | 6,400']);
        yield* press(small.x, small.y);
        yield* point(outer.x + outer.width / 2 - 8, outer.y);

        assert.deepStrictEqual(tooltips(), ['Safari | 1,900']);
    }),
);

it.live(
    'keeps a pressed datum open until the next press',
    Effect.fnUntraced(function* () {
        const { middle, point, press, reported, tooltips } = yield* drawChart(StackedBarCases.sales);
        yield* press(middle('Mar'), 60);
        yield* point(middle('Jun'), 60);
        assert.deepStrictEqual([tooltips(), reported()], [[march], 'Picked 4000, 4900, 5800']);
        yield* press(middle('Jun'), 60);

        assert.deepStrictEqual(tooltips(), ['Jun | Desktop €7,000 | Mobile €6,100 | Partner €3,900']);
    }),
);

it.live(
    'puts the part of a bar under the pointer first, though the end of the next part is nearer',
    Effect.fnUntraced(function* () {
        const { marks, press, reported } = yield* drawChart(StackedBarCases.sales);
        const { x, bottom } = yield* Effect.fromNullishOr(marks().filter(({ series }) => series === 'Mobile')[2]);
        yield* press(x, bottom - 6);

        assert.strictEqual(reported(), 'Picked 4900, 4000, 5800');
    }),
);

it.live(
    'shows the same month in a chart that shares the cursor',
    Effect.fnUntraced(function* () {
        const { middle, point, tooltips } = yield* drawChart(StackedBarCases.shared);
        yield* point(middle('Mar'), 60);

        assert.deepStrictEqual(tooltips(), [march, march]);
    }),
);

it.live(
    'says that a day has no reading while the pointer is over it, and marks the day',
    Effect.fnUntraced(function* () {
        const { container, middle, point, tooltips } = yield* drawChart(LineCases.gap);
        yield* point(middle('3 Mar'), 60);

        assert.deepStrictEqual(tooltips(), ['3 Mar 2026 | No data']);
        const upright = [...container.querySelectorAll<SVGLineElement>('svg line:not(.ts-chart__axes *)')].filter(({ x1, x2, y1, y2 }) => x1.baseVal.value === x2.baseVal.value && Math.abs(y1.baseVal.value - y2.baseVal.value) > 100);
        assert.deepStrictEqual(
            upright.map(({ x1 }) => Math.round(x1.baseVal.value)),
            [Math.round(middle('3 Mar'))],
        );
    }),
);

it.live.each([
    { target: 'a month it does not hold', drawn: drawChart(StackedBarCases.elsewhere) },
    { target: 'a date after its last', drawn: drawChart(LineCases.elsewhere) },
])(
    'opens nothing for $target under a shared cursor',
    Effect.fnUntraced(function* ({ drawn }) {
        const { surface, tooltips } = yield* drawn;

        assert.deepStrictEqual(tooltips(), [null]);
        assert.notInclude(surface.getAttribute('aria-valuetext') ?? '', 'No data');
    }),
);

// --- [KEYBOARD]

it.live.each([
    { chart: 'bars', drawn: drawChart(StackedBarCases.sales), names: '{Home}{ArrowRight}{ArrowRight}', reading: 'Mar: Desktop €5,800, Mobile €4,900 and Partner €4,000' },
    { chart: 'bars', drawn: drawChart(StackedBarCases.sales), names: '{End}', reading: 'Jun: Desktop €7,000, Mobile €6,100 and Partner €3,900' },
    { chart: 'slices', drawn: drawChart(DonutCases.visits), names: '{Home}{ArrowRight}', reading: 'Safari: 1,900' },
    { chart: 'slices, past the last one', drawn: drawChart(DonutCases.visits), names: '{End}{ArrowRight}', reading: 'Chrome: 6,400' },
    { chart: 'half a circle, at its end', drawn: drawChart(DonutCases.half), names: '{End}{ArrowRight}', reading: 'Firefox: 700' },
    { chart: 'rings, inward to the team above', drawn: drawChart(SunburstCases.teams), names: '{End}{ArrowDown}{ArrowDown}', reading: 'Engineering: 47' },
    { chart: 'branches, down to the largest file', drawn: drawChart(TreemapCases.bundle), names: '{Home}{ArrowRight}{ArrowDown}', reading: 'vendor / react-dom.js: vendor 130' },
    { chart: 'branches, where it stays at either end of a row', drawn: drawChart(TreemapCases.bundle), names: '{Home}{ArrowLeft}{ArrowUp}', reading: 'app: 263' },
    { chart: 'branches in Persian, where it stays at either end of a row', drawn: drawChart(TreemapCases.persian), names: '{Home}{ArrowRight}', reading: 'فروش: ۹۷۰' },
    { chart: 'a flow, where it stays above the first and before the first', drawn: drawChart(FlowCases.orders), names: '{Home}{ArrowLeft}{ArrowUp}{ArrowLeft}', reading: 'Search: 420' },
    { chart: 'a flow, along its largest links', drawn: drawChart(FlowCases.orders), names: '{Home}{ArrowRight}{ArrowRight}{ArrowRight}', reading: 'Left: 490' },
    { chart: 'cells', drawn: drawChart(HeatmapCases.activity), names: '{Home}{ArrowRight}{ArrowDown}', reading: `${new Intl.DateTimeFormat('en-GB', { dateStyle: 'full', timeZone: 'UTC' }).format(Date.UTC(2026, 0, 9))}: 4 commits` },
    { chart: 'a line at its gap', drawn: drawChart(LineCases.gap), names: '{Home}{ArrowRight}{ArrowRight}', reading: '3 Mar 2026: No data' },
    { chart: 'a line past its gap', drawn: drawChart(LineCases.gap), names: '{Home}{ArrowRight}{ArrowRight}{ArrowRight}', reading: '4 Mar 2026: 2' },
    { chart: 'a bin, by both its ends in the unit of the axis', drawn: drawChart(HistogramCases.durations), names: '{Home}{ArrowRight}', reading: '20 ms – 30 ms: 5' },
    { chart: 'a chart that waits for its data', drawn: drawChart(StackedBarCases.pending), names: '{End}', reading: 'Loading' },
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

it.live.each([
    { scale: 'a line', drawn: drawChart(LineCases.gap), later: ({ x, end }: Record<'x' | 'half' | 'end', number>) => [x, end] },
    { scale: 'a reversed line', drawn: drawChart(LineCases.reversed), later: ({ x }: Record<'x' | 'half' | 'end', number>) => [0, x] },
    { scale: 'candles, past the whole one it reads', drawn: drawChart(CandlesCases.autumn), later: ({ x, half, end }: Record<'x' | 'half' | 'end', number>) => [x + half, end] },
])(
    'lets what follows the reading step back on $scale, by keys as by pointer',
    Effect.fnUntraced(function* ({ drawn, later }) {
        const { container, keys, marks, surface } = yield* drawn;
        surface.focus();
        yield* keys('{Escape}{Home}{ArrowRight}');
        const rest = yield* Effect.fromNullishOr(container.querySelector<SVGRectElement>('[part~=Chart-later]'));
        const tooltip = yield* Effect.fromNullishOr(container.querySelector<HTMLElement>('[part~=Chart-tooltip]'));
        const plot = yield* Effect.fromNullishOr(container.querySelector<SVGLineElement>('.ts-chart__grid line'));
        const start = plot.x1.baseVal.value;
        const x = Number.Number(tooltip.style.getPropertyValue('--chart-x')) * surface.clientWidth - start;
        const half = Number.ReducerMax.combineAll([0, ...marks().flatMap(({ tag, width }) => (tag === 'rect' ? [width / 2] : []))]);
        const { x: from, width } = rest.getBBox();

        assert.deepStrictEqual(
            [from, from + width].map(Math.round),
            later({ x, half, end: plot.x2.baseVal.value - start }).map((at) => Math.round(start + at)),
        );
    }),
);

it.live(
    'closes what keys opened once focus leaves, keeps it once pinned, and leaves Escape to the dialog around it when nothing is open',
    Effect.fnUntraced(function* () {
        const { act, container, keys, surface, tooltips } = yield* drawChart(StackedBarCases.sales);
        const dialog = yield* attachElement('dialog');
        dialog.append(container);
        yield* act(() => {
            dialog.showModal();
            return Promise.resolve();
        });
        surface.focus();
        yield* keys('{Home}');
        assert.include(tooltips()[0], 'Jan');
        yield* keys('{Tab}');
        assert.deepStrictEqual(tooltips(), [null]);
        surface.focus();
        yield* keys('{Home}{Enter}{Tab}');
        assert.include(tooltips()[0], 'Jan');
        surface.focus();
        yield* keys('{Escape}');
        assert.deepStrictEqual([tooltips(), dialog.open], [[null], true]);
        yield* keys('{Escape}');

        assert.isFalse(dialog.open);
    }),
);

it.live(
    'closes a kept reading on Escape from anywhere and on a press outside, and on no press inside',
    Effect.fnUntraced(function* () {
        const { act, container, keys, middle, press, tooltips } = yield* drawChart(StackedBarCases.sales);
        const away = yield* attachElement('button', { textContent: 'Elsewhere' });
        const legend = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-legend] button'));
        const keep = Effect.andThen(
            press(middle('Mar'), 120),
            Effect.sync(() => {
                assert.isNotNull(tooltips()[0]);
            }),
        );
        const close = {
            press: act(() => userEvent.click(away)),
            escape: Effect.andThen(
                act(() => userEvent.unhover(document.body)),
                keys('{Escape}'),
            ),
        };
        yield* keep;
        yield* act(() => userEvent.click(legend));
        assert.isNotNull(tooltips()[0]);
        const closed = yield* Effect.forEach(Object.values(close), (leave) => Effect.andThen(Effect.andThen(keep, leave), Effect.sync(tooltips)));

        assert.deepStrictEqual(closed, [[null], [null]]);
    }),
);

// --- [INTERVALS]

it.live(
    'selects the months a drag crosses, moves that selection from inside it, and selects by keys',
    Effect.fnUntraced(function* () {
        const { drag, keys, middle, surface, reported } = yield* drawChart(StackedBarCases.brushed);
        yield* drag(middle('Feb'), middle('Apr'), 60);
        assert.strictEqual(reported(), 'Brushed Feb to Apr');
        yield* drag(middle('Mar'), middle('Apr'), 60);
        assert.strictEqual(reported(), 'Brushed Mar to May');
        surface.focus();
        yield* keys('{Escape}{Home}{Shift>}{ArrowRight}{ArrowRight}{/Shift}{Enter}');

        assert.strictEqual(reported(), 'Brushed Jan to Mar');
    }),
);

it.live(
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
        assert.lengthOf(container.querySelectorAll('[part~=Chart-marks]'), 1);
    }),
);

it.live(
    'zooms by keys in the steps the page sets, and pans by what one of them leaves out',
    Effect.fnUntraced(function* () {
        const { keys, surface, reported } = yield* drawChart(ScatterCases.stepped);
        const press = (names: string) =>
            Effect.map(keys(`{Escape}${names}`), () => {
                const [low = 0, high = 0] =
                    reported()
                        ?.match(/-?[\d.]+/gv)
                        ?.map(globalThis.Number) ?? [];
                return { middle: (low + high) / 2, length: high - low };
            });
        surface.focus();
        const closer = yield* press('+');
        const moved = yield* press('{Shift>}{ArrowRight}{/Shift}');

        assert.isAbove(closer.length, 0);
        assert.approximately(moved.length, closer.length, 0.01);
        assert.approximately(moved.middle - closer.middle, closer.length / 2, 0.01);
        yield* press('-');
        assert.strictEqual(reported(), 'Zoomed');
    }),
);

// --- [LEGEND]

it.live(
    'dims every other series while a legend entry is hovered, and reports a pressed one',
    Effect.fnUntraced(function* () {
        const { act, container, marks, reported } = yield* drawChart(ScatterCases.few);
        const west = yield* Effect.fromNullishOr([...container.querySelectorAll('button')].find(({ textContent }) => textContent === 'West'));
        assert.strictEqual(getComputedStyle(west).backgroundColor, 'rgba(0, 0, 0, 0)');
        yield* act(() => userEvent.hover(west));
        assert.deepStrictEqual([...new Set(marks().map(({ series, opacity }) => `${series} ${opacity}`))], ['East 0.25', 'West null']);
        yield* act(() => userEvent.click(west));

        assert.strictEqual(reported(), 'Toggled West');
    }),
);

it.live(
    'rings the reading of a line it tells, and no other',
    Effect.fnUntraced(function* () {
        const { container, keys, surface } = yield* drawChart(LineCases.fine);
        const rings = () => container.querySelectorAll('svg circle').length;
        const before = rings();
        surface.focus();
        yield* keys('{End}');

        assert.deepStrictEqual([before, rings()], [0, 1]);
    }),
);

it.live(
    'keeps its tooltip inside the plot for a reading beyond the range of its axis',
    Effect.fnUntraced(function* () {
        const { container, keys, surface, tooltips } = yield* drawChart(BarsCases.cut);
        const tooltip = yield* Effect.fromNullishOr(container.querySelector('[part~=Chart-tooltip]'));
        surface.focus();
        yield* keys('{End}');
        yield* animationsOf(container).finish;

        assert.include(tooltips()[0], '130');
        assert.isAtLeast(tooltip.getBoundingClientRect().top, surface.getBoundingClientRect().top - 1);
    }),
);
