import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Number } from 'effect';
import { userEvent } from 'vitest/browser';
import { CandlesCases } from '#/candles.cases';
import { DonutCases } from '#/donut.cases';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { serveChart } from '#/fixtures/serve-chart.browser';
import { FlowCases } from '#/flow.cases';
import { HeatmapCases } from '#/heatmap.cases';
import { LiveLineCases } from '#/live-line.cases';
import { ScatterCases } from '#/scatter.cases';
import { StackedBarCases } from '#/stacked-bar.cases';
import { TreemapCases } from '#/treemap.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const paintOf = (shape: SVGGraphicsElement) => {
    const { fill, fillOpacity, opacity } = getComputedStyle(shape);
    return Effect.map(Effect.fromResult(Color.parse(fill)), (paint) => paint.withAlpha((paint.alpha ?? 0) * globalThis.Number(fillOpacity) * globalThis.Number(opacity)));
};

const behind = (text: SVGTextElement) => {
    const { x, y, width, height } = text.getBBox();
    const middle = new DOMPoint(x + width / 2, y + height / 2).matrixTransform(text.getScreenCTM() ?? new DOMMatrix());
    return [...(text.ownerSVGElement?.querySelectorAll<SVGGeometryElement>('path, rect, circle') ?? [])].filter(
        (shape) => shape.closest('defs') === null && getComputedStyle(shape).fill !== 'none' && (shape.compareDocumentPosition(text) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0 && shape.isPointInFill(middle.matrixTransform(shape.getScreenCTM()?.inverse())),
    );
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(
    (['light', 'dark'] as const).flatMap((colorScheme) => [
        { colorScheme, chart: 'candles', drawn: drawChart(CandlesCases.autumn) },
        { colorScheme, chart: 'slices', drawn: drawChart(DonutCases.visits) },
        { colorScheme, chart: 'a flow', drawn: drawChart(FlowCases.returns) },
        { colorScheme, chart: 'tiles', drawn: drawChart(TreemapCases.bundle) },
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
        container.style.setProperty('margin', '1em');
        yield* Effect.promise(() => userEvent.click(container.querySelector('summary') ?? container));

        const found = yield* Effect.promise(() => scanAccessibility(container));
        const page = yield* Effect.fromResult(Color.parse(getComputedStyle(container.ownerDocument.documentElement).backgroundColor));
        const contrasts = yield* Effect.forEach(container.querySelectorAll<SVGTextElement>('svg text'), (text) => Effect.zipWith(paintOf(text), Effect.forEach(behind(text), paintOf), (ink, layers) => ink.contrast(Array.reduce(layers, page, (under, layer) => layer.compositeOver(under)))));

        const outlined = [...container.querySelectorAll('svg text')].map((text) => getComputedStyle(text)).filter(({ stroke }) => stroke !== 'none');
        const edges = yield* Effect.forEach(outlined, ({ fill, stroke }) => Effect.zipWith(Effect.fromResult(Color.parse(fill)), Effect.fromResult(Color.parse(stroke)), (ink, edge) => ink.contrast(edge)));

        assert.deepStrictEqual(
            found.filter(({ rule, outcome, target }) => !(rule === 'color-contrast' && outcome === 'incomplete' && target.startsWith('text'))),
            [],
        );
        assert.isAtLeast(Number.ReducerMin.combineAll([...contrasts, ...edges]), 4.5);
    }),
);

it.effect.each([serveChart(CandlesCases.autumn), serveChart(DonutCases.visits), serveChart(HeatmapCases.activity), serveChart(LiveLineCases.paused), serveChart(ScatterCases.symbols), serveChart(StackedBarCases.patterned)])(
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
