import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Array, DateTime, Effect, Number } from 'effect';
import { userEvent } from 'vitest/browser';
import { DonutCases } from '#/donut.cases';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { levels } from '#/fixtures/levels.browser';
import { samples } from '#/fixtures/samples.browser';
import { HistogramCases } from '#/histogram.cases';
import { LineCases } from '#/line.cases';
import { LiveLineCases } from '#/live-line.cases';
import { RadarCases } from '#/radar.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';
import { SunburstCases } from '#/sunburst.cases';
import { TreemapCases } from '#/treemap.cases';

// --- [VALUES] --------------------------------------------------------------------------

const NOWHERE = { x: 0, left: 0, right: 0, top: 0, bottom: 0 };

// --- [FIXTURES] ------------------------------------------------------------------------

const rising = { ticks: 4, rows: [0, 4].map((level) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 3, day: 1 + level })), level })) };

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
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

it.live(
    'stacks each month to the sum its axis reads',
    Effect.fnUntraced(function* () {
        const { marks, valueAt } = yield* drawChart(StackedBarCases.sales);
        const { top, bottom } = yield* Effect.fromNullishOr(marks().filter(({ series }) => series === 'Mobile')[2]);

        assert.approximately(valueAt('y', bottom), 5.8, 0.06);
        assert.approximately(valueAt('y', top), 5.8 + 4.9, 0.06);
    }),
);

it.live(
    'places marks with their axes at a new width, and fades the old ones out for new data',
    Effect.fnUntraced(function* () {
        const { act, container, hold, marks, ticks } = yield* drawChart(ScatterCases.few);
        const fading = () => container.getAnimations({ subtree: true }).length;
        const before = ticks('x').at(-1)?.x ?? 0;
        yield* act(() => {
            container.style.inlineSize = '500px';
            return vi.waitFor(() => assert.isBelow(ticks('x').at(-1)?.x ?? 0, before));
        });
        assert.strictEqual(fading(), 0);
        yield* hold({ rows: samples(9) });
        assert.strictEqual(fading(), 2);
        assert.strictEqual(marks().length, 12 + 9);
        yield* animationsOf(container).finish;
        yield* act(() => vi.waitFor(() => assert.strictEqual(marks().length, 9)));

        assert.strictEqual(fading(), 0);
    }),
);

it.live.each([
    {
        shape: 'bars from zero, gains up and losses down',
        opened: drawChart(StackedBarCases.empty).pipe(
            Effect.tap(({ hold }) =>
                hold([
                    { month: 'Jan', channel: 'Desktop', revenue: 4000 },
                    { month: 'Feb', channel: 'Desktop', revenue: -4000 },
                ]),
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
        opened: drawChart(LineCases.empty).pipe(Effect.tap(({ hold }) => hold(rising))),
        spots: ([line = NOWHERE]: readonly (typeof NOWHERE)[]) => {
            const along = (share: number) => ({ x: line.left + share * (line.right - line.left), y: line.bottom + share * (line.top - line.bottom) });
            return { early: [along(0.05)], late: [along(0.95)] };
        },
    },
])(
    'opens rows that arrive later: $shape',
    Effect.fnUntraced(function* ({ opened, spots }) {
        const { container, marks, surface } = yield* opened;
        yield* animationsOf(container).seek({ elapsed: '40 millis' });
        const opening = yield* pixelsOf(surface);
        yield* animationsOf(container).seek({ progress: 1 });
        const whole = yield* pixelsOf(surface);
        const { early, late } = spots(marks());
        const changed = ({ x, y }: { readonly x: number; readonly y: number }) => Array.zipWith(opening.at(x, y), whole.at(x, y), (one, other) => Math.abs(one - other) > 40).some(Boolean);

        assert.deepStrictEqual([early.map(changed), late.map(changed)], [early.map(() => false), late.map(() => true)]);
    }),
);

it.live(
    'runs one fade on over every value that comes meanwhile, and fades the next change after it',
    Effect.fnUntraced(function* () {
        const { act, container, hold, marks } = yield* drawChart(ScatterCases.few);
        const moves = animationsOf(container);
        const strengths = () => [...container.querySelectorAll('[data-entering], [data-ending-style]')].map((group) => globalThis.Number(getComputedStyle(group).opacity));
        yield* hold({ rows: samples(9) });
        yield* moves.seek({ progress: 0.5 });
        const halfway = strengths();
        yield* hold({ rows: samples(7) });

        assert.deepStrictEqual([marks().length, strengths()], [12 + 7, halfway]);
        assert.approximately(Number.sumAll(halfway), 1, 0.01);
        yield* moves.finish;
        yield* act(() => vi.waitFor(() => assert.lengthOf(marks(), 7)));
        yield* hold({ rows: samples(6) });

        assert.lengthOf(marks(), 7 + 6);
    }),
);

it.live(
    'keeps what did not change at full strength while the rest fades',
    Effect.fnUntraced(function* () {
        const { container, hold, marks, surface } = yield* drawChart(ScatterCases.few);
        const [{ x, y } = { x: 0, y: 0 }] = marks();
        const rest = yield* pixelsOf(surface);
        yield* hold({ rows: samples(12).map((row, index) => (index === 5 ? { ...row, latency: row.latency + 10 } : row)) });
        yield* animationsOf(container).seek({ progress: 0.5 });
        const midway = yield* pixelsOf(surface);

        Array.zip(midway.at(Math.round(x), Math.round(y)), rest.at(Math.round(x), Math.round(y))).forEach(([channel, reference]) => assert.approximately(channel, reference, 3));
    }),
);

it.live(
    'slides a line whose window moves on by a day, with every day at its own value on the way',
    Effect.fnUntraced(function* () {
        const { act, container, hold, marks, surface } = yield* drawChart(LineCases.week);
        const moves = animationsOf(container);
        const low = Effect.map(pixelsOf(surface), (pixels) => {
            const row = Array.makeBy(Math.floor(pixels.width), (x) => x).filter((x) => x > left - 4 && !Array.zip(pixels.at(x, foot), pixels.at(2, 2)).every(([channel, ground]) => Math.abs(channel - ground) < 40));
            return (Number.ReducerMin.combineAll(row) + Number.ReducerMax.combineAll(row)) / 2;
        });
        const [{ left, right, bottom } = { left: 0, right: 0, bottom: 0 }] = marks();
        const foot = Math.round(bottom) - 3;
        const day = (right - left) / 4;
        assert.approximately(yield* low, left + day, 2);
        yield* hold(levels(4, { '2026-03-02': 0, '2026-03-03': 4, '2026-03-04': 1, '2026-03-05': 3, '2026-03-06': 2 }));
        assert.isNotNull(container.querySelector('[data-slides]'));
        yield* moves.seek({ progress: 0 });
        assert.approximately(yield* low, left + day, 2);
        yield* moves.seek({ progress: 0.3 });
        const halfway = yield* low;
        assert.isTrue(halfway > left + 4 && halfway < left + day - 4, `${halfway} lies between ${left} and ${left + day}`);
        yield* moves.finish;
        yield* act(() => vi.waitFor(() => assert.isNull(container.querySelector('[data-slides]'))));

        assert.approximately(yield* low, marks()[0]?.left ?? 0, 4);
    }),
);

it.live.each([
    { cue: 'dashes', drawn: drawChart(LiveLineCases.dashed), series: 2 },
    { cue: 'patterns', drawn: drawChart(StackedBarCases.patterned), series: 3 },
    { cue: 'symbols', drawn: drawChart(ScatterCases.symbols), series: 2 },
    { cue: 'patterns of a radar', drawn: drawChart(RadarCases.pupils), series: 2 },
])(
    'draws each key as its series is drawn, so $cue tell them apart without color',
    Effect.fnUntraced(function* ({ drawn, series }) {
        const { container } = yield* drawn;
        const paint = (element: Element) => ['fill', 'stroke', 'stroke-dasharray', 'stroke-width'].map((name) => element.getAttribute(name));
        const entries = [...container.querySelectorAll('.part-Chart-legendItem')].map((entry) => ({ name: entry.textContent.trim(), shapes: [...entry.querySelectorAll('.part-Chart-key :not(g)')] }));

        assert.lengthOf(entries, series);
        entries.forEach(({ name, shapes }) => assert.includeDeepMembers([...container.querySelectorAll(`.part-Chart-marks [data-series="${name}"]`)].map(paint), shapes.map(paint)));
        assert.lengthOf(new Set(entries.map(({ shapes }) => shapes.map((shape) => [shape.tagName, shape.getAttribute('d'), shape.getAttribute('stroke-dasharray'), /pattern-\d/v.exec(shape.getAttribute('fill') ?? '')?.[0]].join()).join(' '))), series);
    }),
);

it.effect(
    'draws the key of a branch in the full color of its tiles, and not in the tint of its heading',
    Effect.fnUntraced(function* () {
        const { container } = yield* drawChart(TreemapCases.bundle);
        const keys = [...container.querySelectorAll('.part-Chart-key rect')];

        assert.deepStrictEqual(
            keys.map((key) => key.getAttribute('fill-opacity') ?? '1'),
            Array.makeBy(5, () => '1'),
        );
    }),
);

it.live(
    'leads from a name to its slice by an unbroken line, whatever dashes its series has',
    Effect.fnUntraced(function* () {
        const { container } = yield* drawChart(DonutCases.visits);
        const leaders = [...container.querySelectorAll('.ts-chart__text [fill=none]')];

        assert.deepStrictEqual(
            leaders.map((leader) => leader.getAttribute('stroke-dasharray')),
            [null, null, null],
        );
    }),
);

it.live(
    'draws the dots a zoom shows alone, each of them whole at the edge of the plot',
    Effect.fnUntraced(function* () {
        const { marks, surface, valueAt, ticks } = yield* drawChart(ScatterCases.zoomed);
        const pixels = yield* pixelsOf(surface);
        const [{ x: edge } = { x: 0 }] = ticks('x');
        const { x: center, y } = yield* Effect.fromNullishOr(marks().find(({ x }) => Math.abs(x - edge) < 0.5));

        assert.isBelow(marks().length, 3001 / 4);
        marks().forEach(({ x }) => assert.isTrue(valueAt('x', x) > 38 && valueAt('x', x) < 62));
        [center - 2, center + 2].forEach((x) => assert.isAbove(Number.sumAll(Array.zipWith(pixels.at(Math.round(x), Math.round(y)), pixels.at(2, 2), (channel, ground) => Math.abs(channel - ground))), 150));
    }),
);

it.live(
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

it.live(
    'gives samples that are all equal a bar a person can see',
    Effect.fnUntraced(function* () {
        const { marks } = yield* drawChart(HistogramCases.equal);
        const widths = marks().map(({ width }) => width);

        assert.isAbove(Number.ReducerMax.combineAll(widths), 20);
    }),
);

it.live.each([
    { chart: 'slices', drawn: drawChart(DonutCases.visits), table: ['Value', 'Chrome 6,400', 'Safari 1,900', 'Firefox 700'] },
    { chart: 'slices of pages, the first of them /', drawn: drawChart(DonutCases.pages), table: ['Value', '/ 97', '/about 2', '/work 1'] },
    { chart: 'stacked bars', drawn: drawChart(StackedBarCases.sales), table: ['Desktop Mobile Partner', 'Jan €3,200 €1,800 €900'] },
])(
    'lists $chart with one column for each value a row holds',
    Effect.fnUntraced(function* ({ drawn, table }) {
        const { act, container } = yield* drawn;
        yield* act(() => userEvent.click(container.querySelector('summary') ?? container));
        const rows = [...container.querySelectorAll('tr')].map((row) =>
            [...row.children]
                .map(({ textContent }) => textContent)
                .join(' ')
                .trim(),
        );

        assert.deepStrictEqual(rows.slice(0, table.length), table);
    }),
);

it.live(
    'gives an amount below zero or missing no slice, and lists and speaks it as it is',
    Effect.fnUntraced(function* () {
        const { act, container, keys, surface } = yield* drawChart(DonutCases.refunded);
        const texts = (parts: string) => [...container.querySelectorAll(parts)].map(({ textContent }) => textContent);
        yield* act(() => userEvent.click(container.querySelector('summary') ?? container));
        surface.focus();
        const walked = yield* Effect.forEach(['{Home}', '{ArrowRight}', '{ArrowRight}', '{ArrowRight}'], (key) => Effect.map(keys(key), () => surface.getAttribute('aria-valuetext')));

        assert.sameMembers(texts('.part-Chart-marks text'), ['Sales 80%', 'Fees 20%']);
        assert.deepStrictEqual(texts('.part-Chart-legendItem'), ['Sales', 'Refunds', 'Fees', 'Gifts']);
        assert.deepStrictEqual(texts('tbody tr'), ['Sales800', 'Refunds-300', 'Fees200', 'GiftsNo data']);
        assert.sameMembers(walked, ['Sales: 800', 'Refunds: -300', 'Fees: 200', 'Gifts: No data']);
    }),
);

it.live(
    'says that there is no data where no amount is above zero',
    Effect.fnUntraced(function* () {
        const { container, marks, surface } = yield* drawChart(DonutCases.onlyRefunds);

        assert.isEmpty(marks());
        assert.strictEqual(container.querySelector('.part-Chart-empty')?.textContent, 'No data');
        assert.strictEqual(surface.getAttribute('aria-valuetext'), 'No data');
    }),
);

it.live.each([
    { parts: 'rings', drawn: drawChart(SunburstCases.corrected), unseen: 'Moved', rows: ['Finance5', 'Design5', 'ProductDesign8', 'MovedDesign-3'], names: '{End}{ArrowLeft}', reading: 'Moved: Design -3' },
    { parts: 'tiles', drawn: drawChart(TreemapCases.changed), unseen: 'removed.js', rows: ['app40', 'icons.svg40', 'app / added.jsapp60', 'app / removed.jsapp-20'], names: '{Home}{ArrowDown}{ArrowRight}', reading: 'app / removed.js: app -20' },
])(
    'lists and speaks an amount below zero in $parts, and draws nothing for it',
    Effect.fnUntraced(function* ({ drawn, unseen, rows, names, reading }) {
        const { act, container, keys, surface } = yield* drawn;
        const texts = (parts: string) => [...container.querySelectorAll(parts)].map(({ textContent }) => textContent);
        yield* act(() => userEvent.click(container.querySelector('summary') ?? container));
        surface.focus();
        yield* keys(names);

        assert.sameMembers(texts('tbody tr'), rows);
        assert.strictEqual(surface.getAttribute('aria-valuetext'), reading);
        assert.isEmpty(texts('.part-Chart-marks text').filter((text) => text.includes(unseen)));
    }),
);
