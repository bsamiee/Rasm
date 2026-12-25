import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { DonutCases } from '#/donut.cases';
import { servedChart } from '#/fixtures/served-chart.browser';
import { HeatmapCases } from '#/heatmap.cases';
import { LineCases } from '#/line.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { SparklineCases } from '#/sparkline.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { ...servedChart(DonutCases.visits), marks: 3 },
    { ...servedChart(HeatmapCases.activity), marks: 90 },
    { ...servedChart(LiveLineCases.running), marks: 2 },
    { ...servedChart(ScatterCases.symbols), marks: 60 },
    { ...servedChart(SparklineCases.trends), marks: 2 },
    { ...servedChart(StackedBarCases.patterned), marks: 18 },
])(
    'renders valid markup without a browser for $name',
    Effect.fnUntraced(function* ({ rendered, marks }) {
        const { html, failures } = yield* rendered;

        assert.deepStrictEqual(failures, []);
        assert.strictEqual(html.split('data-series=').length - 1, marks);
        yield* validateHtml(`<!DOCTYPE html><html lang="en"><head><title>Chart</title></head><body>${html}</body></html>`);
    }),
);

it.effect(
    'turns the pattern of each series by an angle of its own',
    Effect.fnUntraced(function* () {
        const { html } = yield* servedChart(StackedBarCases.patterned).rendered;
        const angles = Array.fromIterable(html.matchAll(/patternTransform="rotate\((?<angle>[^\)]*)\)"/gv)).map(({ groups }) => groups?.['angle']);

        assert.deepStrictEqual(angles, ['45', '0', '135']);
    }),
);

it.effect(
    'keeps rows out of the state a page carries',
    Effect.fnUntraced(function* () {
        const few = yield* servedChart(ScatterCases.few).rendered;
        const many = yield* servedChart(ScatterCases.canvas).rendered;

        assert.deepStrictEqual(many.state, few.state);
    }),
);

it.effect(
    'builds no date formatter to draw a chart again',
    Effect.fnUntraced(function* () {
        const { rendered } = servedChart(LineCases.persian);
        yield* rendered;
        const formatters = vi.spyOn(Intl, 'DateTimeFormat');
        yield* rendered;

        assert.strictEqual(formatters.mock.calls.length, 0);
    }),
);
