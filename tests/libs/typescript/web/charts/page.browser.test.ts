import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { userEvent } from 'vitest/browser';
import { CandlesCases } from '#/candles.cases';
import { DonutCases } from '#/donut.cases';
import { drawChart } from '#/fixtures/drawn-chart';
import { servedChart } from '#/fixtures/served-chart';
import { HeatmapCases } from '#/heatmap.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(
    (['light', 'dark'] as const).flatMap((colorScheme) => [
        { colorScheme, chart: 'candles', drawn: drawChart(CandlesCases.autumn) },
        { colorScheme, chart: 'slices', drawn: drawChart(DonutCases.visits) },
        { colorScheme, chart: 'cells', drawn: drawChart(HeatmapCases.activity) },
        { colorScheme, chart: 'a live line', drawn: drawChart(LiveLineCases.paused) },
        { colorScheme, chart: 'points on a canvas', drawn: drawChart(ScatterCases.canvas) },
        { colorScheme, chart: 'patterned bars', drawn: drawChart(StackedBarCases.patterned) },
        { colorScheme, chart: 'bars in Persian', drawn: drawChart(StackedBarCases.persian, { dir: 'rtl', lang: 'fa' }) },
    ]),
)(
    'passes axe-core WCAG 2.2 AA for $chart in $colorScheme, its table open',
    Effect.fnUntraced(function* ({ colorScheme, drawn }) {
        yield* emulateMedia({ colorScheme });
        const { container } = yield* drawn;
        yield* Effect.promise(() => userEvent.click(container.querySelector('summary') ?? container));

        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.effect.each([servedChart(CandlesCases.autumn), servedChart(DonutCases.visits), servedChart(HeatmapCases.activity), servedChart(LiveLineCases.paused), servedChart(ScatterCases.symbols), servedChart(StackedBarCases.patterned)])(
    'adopts every element a server drew for $name',
    Effect.fnUntraced(function* ({ rendered, adopt }) {
        const { html, state } = yield* rendered;
        const container = yield* attachElement('div', { innerHTML: html });
        const drawn = [...container.querySelectorAll('*')];
        yield* adopt(container, state);

        assert.isAbove(drawn.length, 10);
        assert.deepStrictEqual(
            drawn.filter((element) => !element.isConnected),
            [],
        );
    }),
);
