import { assert, it } from '@effect/vitest';
import { redraw } from '@rasm/web-charts/scene/redraw';
import { dodgeY } from '@tanstack/charts/dodge';
import { dot } from '@tanstack/charts/dot';
import { compositeMark } from '@tanstack/charts/mark/composite';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { createChartScene, defineChart } from '@tanstack/charts/scene';
import type { ChartValue } from '@tanstack/charts/types';
import { samples } from '#/fixtures/samples.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const rows = samples(12);

const size = { width: 400, height: 200 };

const scales = { x: { scale: scaleLinear }, y: { scale: scaleLinear } };

const spread = dot(rows, { x: 'load', y: 'latency' });

const swarm = dot(rows, { x: 'load', layout: dodgeY() });

const composed = compositeMark([spread, dot(rows, { id: 'ring', x: 'load', y: 'latency', r: 8 })]);

const liftWest: Parameters<typeof redraw<(typeof rows)[number], ChartValue, ChartValue, ChartValue, ChartValue, string, string>>[1] = ({ mapSiblings, pointsOf, render, surface }) =>
    mapSiblings(render(surface), (siblings) =>
        siblings.map((node) => {
            const [point] = pointsOf(node);
            return node.kind === 'dot' && point?.datum.region === 'West' ? { ...node, y: node.y - 5, interaction: { point: { ...point, y: point.y - 5 } } } : node;
        }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { mark: 'dots', before: createChartScene(defineChart({ marks: [spread], scales }), size), after: createChartScene(defineChart({ marks: [redraw(spread, liftWest)], scales }), size) },
    { mark: 'dots that lay themselves out', before: createChartScene(defineChart({ marks: [swarm], scales: { ...scales, y: null } }), size), after: createChartScene(defineChart({ marks: [redraw(swarm, liftWest)], scales: { ...scales, y: null } }), size) },
    { mark: 'marks composed into one', before: createChartScene(defineChart({ marks: [composed], scales }), size), after: createChartScene(defineChart({ marks: [redraw(composed, liftWest)], scales }), size) },
])('reads each datum of $mark once, where its change put it', ({ before, after }) => {
    assert.deepStrictEqual(
        after.points.map(({ key, x, y }) => ({ key, x, y })),
        before.points.map(({ key, x, y, datum }) => ({ key, x, y: y - 5 * Number(datum.region === 'West') })),
    );
});
