import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Effect } from 'effect';
import { DonutCases } from '#/donut.cases';
import { servedChart } from '#/fixtures/served-chart';
import { HeatmapCases } from '#/heatmap.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { SparklineCases } from '#/sparkline.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { ...servedChart(DonutCases.visits), marks: 3 },
    { ...servedChart(HeatmapCases.activity), marks: 182 },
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
    'keeps rows out of the state a page carries',
    Effect.fnUntraced(function* () {
        const few = yield* servedChart(ScatterCases.few).rendered;
        const many = yield* servedChart(ScatterCases.canvas).rendered;

        assert.deepStrictEqual(many.state, few.state);
    }),
);
