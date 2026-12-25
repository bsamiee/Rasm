import { assert, it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Array, Effect } from 'effect';
import { vi } from 'vitest';
import { DonutCases } from '#/donut.cases';
import { serveChart } from '#/fixtures/serve-chart.browser';
import { HeatmapCases } from '#/heatmap.cases';
import { LineCases } from '#/line.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { SparklineCases } from '#/sparkline.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { ...serveChart(DonutCases.visits), marks: 3 },
    { ...serveChart(HeatmapCases.activity), marks: 90 },
    { ...serveChart(LiveLineCases.running), marks: 2 },
    { ...serveChart(ScatterCases.symbols), marks: 60 },
    { ...serveChart(SparklineCases.trends), marks: 2 },
    { ...serveChart(StackedBarCases.patterned), marks: 18 },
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
        const { html } = yield* serveChart(StackedBarCases.patterned).rendered;
        const angles = Array.fromIterable(html.matchAll(/patternTransform="rotate\((?<angle>[^\)]*)\)"/gv)).map(({ groups }) => groups?.['angle']);

        assert.deepStrictEqual(angles, ['45', '0', '135']);
    }),
);

it.effect(
    'keeps rows out of the state a page carries',
    Effect.fnUntraced(function* () {
        const few = yield* serveChart(ScatterCases.few).rendered;
        const many = yield* serveChart(ScatterCases.canvas).rendered;

        assert.deepStrictEqual(many.state, few.state);
    }),
);

it.effect(
    'builds no date formatter to draw a chart again',
    Effect.fnUntraced(function* () {
        const { rendered } = serveChart(LineCases.persian);
        yield* rendered;
        const formatters = vi.spyOn(Intl, 'DateTimeFormat');
        yield* rendered;

        assert.strictEqual(formatters.mock.calls.length, 0);
    }),
);
