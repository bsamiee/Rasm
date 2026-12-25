import '@rasm/web-charts/charts.css';
import { Workload } from '@rasm/bench/workload';
import { chart } from '@rasm/web-charts/chart';
import { downsample } from '@rasm/web-charts/downsample';
import { ChartProvider } from '@rasm/web-charts/provider';
import { dot } from '@tanstack/charts/dot';
import { lineY } from '@tanstack/charts/line';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import { Array, DateTime, Effect, Function, Number, Schema } from 'effect';
import { BrowserHost, Html } from 'effect/ui/html';
import { assert, describe, it, vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Samples = Schema.Array(Schema.Struct({ load: Schema.Finite, latency: Schema.Finite }));

const Quotes = Schema.Array(Schema.Struct({ at: Schema.Date, price: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const samples = (count: number, shift: number) => Array.makeBy(count, (index) => ({ load: (index * 61.8 + shift) % 100, latency: (index * 38.2 + shift) % 60 }));

const quotes = (count: number, since: number) => Array.makeBy(count, (index) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe(since + (index * 10_000) / count)), price: 100 + Math.sin((since + index * 10_000) / count / 700) * 3 }));

const Scatter = chart({ name: 'BenchScatter', data: Samples, definition: (rows) => defineChart({ marks: [dot(rows, { x: 'load', y: 'latency', r: 2 })], scales: { x: { scale: scaleLinear().domain([0, 100]) }, y: { scale: scaleLinear().domain([0, 60]) } } }) });

const Line = chart({
    name: 'BenchLine',
    data: Quotes,
    feed: (rows) => ({ rows, x: 'at', y: 'price', window: '10 seconds' }),
    definition: (_quotes, _environment, { x, y, rows }) => defineChart({ marks: [lineY(rows, { x: 'at', y: 'price' })], scales: { x: { scale: scaleUtc().domain(x) }, y: { scale: scaleLinear().domain(y) } }, clip: true }),
});

const locale = new Intl.Locale('en');

const ScatterPage = Html.component({ name: 'ScatterPage', props: Schema.Struct({ rows: Samples, markBudget: Schema.Int }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => ChartProvider(h, { props: { locale, markBudget: h.props.markBudget }, view: () => Scatter(h, { props: { data: h.props.rows, label: 'Latency by load' }, view: (parts) => parts.figure(h) }) }),
});

const LinePage = Html.component({ name: 'LinePage', props: Schema.Struct({ rows: Quotes }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => ChartProvider(h, { props: { locale }, view: () => Line(h, { props: { data: h.props.rows, label: 'Price' }, view: (parts) => parts.figure(h) }) }),
});

const container = Effect.acquireRelease(
    Effect.sync(() => {
        const node = document.createElement('div');
        node.style.inlineSize = '720px';
        document.body.append(node);
        return node;
    }),
    (node) =>
        Effect.sync(() => {
            node.remove();
        }),
);

const steppedFrames = Effect.acquireRelease(
    Effect.sync(() => vi.useFakeTimers({ toFake: ['requestAnimationFrame', 'cancelAnimationFrame'] })),
    () => Effect.sync(() => vi.useRealTimers()),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const waitForRender = Effect.promise(() => scheduler.postTask(Function.constVoid, { priority: 'background' }));

const waitForPlot = (node: HTMLElement, selector: string) =>
    Effect.promise(() =>
        vi.waitFor(() => {
            assert.strictEqual(node.querySelector<SVGSVGElement>('[part~=Chart-plot] > svg')?.viewBox.baseVal.width, 720);
            assert.isNotNull(node.querySelector(selector));
        }),
    );

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/web-charts', () => {
    it.for([
        { drawing: 'SVG', markBudget: Number.Number.MAX_SAFE_INTEGER, selector: 'circle' },
        { drawing: 'canvas', markBudget: 0, selector: 'canvas' },
    ])('points that all move, drawn as $drawing', ({ drawing, markBudget, selector }, { bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            const inputs = yield* Effect.forEach(
                [400, 4000],
                Effect.fnUntraced(function* (count) {
                    const here = samples(count, 0);
                    const node = yield* container;
                    const root = yield* BrowserHost.mountEffect(ScatterPage, { rows: here, markBudget }, node, { head: false, key: `${drawing}-${count}` });
                    yield* waitForPlot(node, selector);
                    return [count, { node, root, here, there: samples(count, 7) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload(`chart ${drawing} points`, {
                        work: ({ node, root, here, there }) =>
                            Effect.forEach([there, here], (rows) =>
                                Effect.sync(() => {
                                    root.setProps({ rows, markBudget });
                                }).pipe(
                                    Effect.andThen(waitForRender),
                                    Effect.map(() => ({ circles: node.querySelectorAll('[part~=Chart-marks] svg > g:not([data-ending-style]) circle').length, painted: node.querySelector('canvas') !== null })),
                                ),
                            ).pipe(run),
                        verify: (drawn, { here }) => {
                            const expected = drawing === 'SVG' ? { circles: here.length, painted: false } : { circles: 0, painted: true };
                            assert.deepStrictEqual(drawn, [expected, expected]);
                        },
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise),
    );

    it('frames of a live line whose feed restarts, then moves on', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context());
            yield* steppedFrames;
            const inputs = yield* Effect.forEach(
                [60, 600],
                Effect.fnUntraced(function* (count) {
                    const earlier = quotes(count, 0);
                    const node = yield* container;
                    const root = yield* BrowserHost.mountEffect(LinePage, { rows: earlier }, node, { head: false, key: `line-${count}` });
                    yield* waitForPlot(node, 'path[data-series]');
                    yield* Effect.sync(() => vi.advanceTimersByTime(60_000));
                    return [count, { node, root, earlier, later: quotes(count, 1000) }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('chart ten frames of a feed, rows', {
                        work: ({ node, root, earlier, later }) =>
                            Effect.forEach([earlier, later], (rows) =>
                                Effect.andThen(
                                    Effect.sync(() => {
                                        root.setProps({ rows });
                                    }),
                                    Effect.forEach(Array.range(1, 5), () =>
                                        Effect.sync(() => vi.advanceTimersToNextFrame()).pipe(
                                            Effect.andThen(waitForRender),
                                            Effect.map(() => node.querySelector('path[data-series]')?.getAttribute('d')),
                                        ),
                                    ),
                                ),
                            ).pipe(run),
                        verify: (lines) => {
                            assert.strictEqual(new Set(lines.flat()).size, 10);
                        },
                        digest: (lines) => lines.flat().length,
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('a long line thinned to the pixels of its window', ({ bench }) => {
        const inputs = [20_000, 200_000].map((count) => {
            const spike = { at: count / 2, price: 200 };
            return [count, { spike, window: [count / 4, (count * 3) / 4] as const, rows: Array.makeBy(count, (at) => (at === spike.at ? spike : { at, price: 100 + Math.sin(at / 700) * 3 + Math.sin(at / 3) })) }] as const;
        });
        return Workload.measure(bench, inputs, (workload) => [
            workload('downsample rows', {
                work: ({ rows, window }) => downsample(rows, { x: 'at', y: 'price', columns: 720, window }),
                verify: (kept, { spike }) => {
                    assert.include(kept, spike);
                    assert.isAtMost(kept.length, 720 * 5 + 2);
                },
            }),
        ]);
    });
});
