import { assert, it } from '@effect/vitest';
import { flowDiagram } from '@rasm/web-charts/flow-diagram';
import { ChartTheme } from '@rasm/web-charts/theme';
import { findNearestPoint } from '@tanstack/charts/scene';
import type { SceneNode } from '@tanstack/charts/types';
import { Array, Number, Schema } from 'effect';
import { compileScene } from '#/fixtures/compile-scene';

// --- [VALUES] --------------------------------------------------------------------------

const size = { width: 640, height: 360 };

// --- [TYPES] ---------------------------------------------------------------------------

const Row = Schema.Struct({ from: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 7 })), to: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 7 })), count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 90 })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const diagram = (rows: readonly (typeof Row.Type)[]) => flowDiagram(rows, { theme: ChartTheme.make({}), source: ({ from }) => `Stage ${from}`, target: ({ to }) => `Stage ${to}`, value: ({ count }) => count });

const linksOf = ({ leaves }: ReturnType<typeof compileScene>) => leaves.flatMap(({ node }) => ((node.kind === 'area' || node.kind === 'polyline') && node.interaction?.point !== undefined ? [{ node, point: node.interaction.point }] : []));
const drawnAs = (compiled: ReturnType<typeof compileScene>, kind: SceneNode['kind']) => linksOf(compiled).filter(({ node }) => node.kind === kind);
const thickness = (node: SceneNode) => (node.kind === 'area' ? Math.abs((node.points[0]?.[1] ?? 0) - (node.points.at(-1)?.[1] ?? 0)) : (node.style?.strokeWidth ?? 0));

const inside = (node: SceneNode): readonly (readonly [number, number])[] => {
    const outline = node.kind === 'area' ? node.points : [];
    const middle = Array.zipWith(outline.slice(0, outline.length / 2), outline.toReversed(), ([x, top], [, bottom]) => [x, (top + bottom) / 2] as const);
    return Array.zipWith(middle, middle.slice(1), ([x1, y1], [x2, y2]) => [(x1 + x2) / 2, (y1 + y2) / 2] as const).filter((_place, index) => (middle[index]?.[0] ?? 0) !== middle[index + 1]?.[0]);
};

const assertEveryRow = (rows: readonly (typeof Row.Type)[]) => {
    const compiled = compileScene(diagram(rows), size);
    const links = linksOf(compiled);
    const unit = thickness(links[0]?.node ?? { kind: 'group', key: '', children: [] }) / globalThis.Number(links[0]?.point.yValue ?? 1);

    assert.sameMembers(
        links.map(({ point }) => point.yValue),
        rows.map(({ count }) => count),
    );
    links.forEach(({ node, point }) => {
        assert.approximately(thickness(node), unit * globalThis.Number(point.yValue), 0.01);
        assert.isTrue(node.points.every(([x, y]) => Number.between(x, { minimum: -1, maximum: size.width + 1 }) && Number.between(y, { minimum: -1, maximum: size.height + 1 })));
    });
    assert.deepStrictEqual(compiled.overlaps, []);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('draws every row of any network once, returns included, at a thickness in proportion to its amount and inside the plot', { rows: Schema.Array(Row).check(Schema.isBetweenLength(1, 14)) }, ({ rows }) => {
    assertEveryRow(rows);
});

it.each([{ rows: [] }, { rows: [{ from: 0, to: 1, count: 0 }] }])('draws nothing for rows that send nothing, $rows', ({ rows }) => {
    assert.deepStrictEqual(compileScene(diagram(rows), size).scene.points, []);
});

it('keeps wide returns between inner stops inside the plot', () => {
    assertEveryRow([
        { from: 6, to: 0, count: 4 },
        { from: 4, to: 3, count: 1 },
        { from: 0, to: 2, count: 5 },
        { from: 7, to: 1, count: 16 },
        { from: 2, to: 3, count: 4 },
        { from: 2, to: 1, count: 5 },
        { from: 1, to: 7, count: 35 },
        { from: 6, to: 3, count: 28 },
        { from: 3, to: 6, count: 52 },
    ]);
});

it('reads a band wherever the pointer is on it', () => {
    const compiled = compileScene(
        diagram([
            { from: 0, to: 1, count: 80 },
            { from: 0, to: 2, count: 20 },
            { from: 1, to: 3, count: 80 },
        ]),
        size,
    );
    const missed = linksOf(compiled).flatMap(({ node, point }) => inside(node).filter(([x, y]) => findNearestPoint(compiled.scene, x, y, 0)?.key !== point.key));

    assert.deepStrictEqual(missed, []);
    assert.deepStrictEqual(
        Array.map(linksOf(compiled), ({ node }) => inside(node).length > 0),
        [true, true, true],
    );
});

it('sends the smallest flow of each circle back below the others', () => {
    const compiled = compileScene(
        diagram([
            { from: 0, to: 1, count: 90 },
            { from: 1, to: 2, count: 80 },
            { from: 2, to: 1, count: 7 },
            { from: 2, to: 0, count: 5 },
            { from: 2, to: 2, count: 3 },
        ]),
        size,
    );
    const lowest = (kind: SceneNode['kind']) => Number.ReducerMax.combineAll(drawnAs(compiled, kind).flatMap(({ node }) => node.points.map(([, y]) => y)));

    assert.sameMembers(
        drawnAs(compiled, 'polyline').map(({ point }) => point.yValue),
        [3, 5, 7],
    );
    assert.isAbove(lowest('polyline'), lowest('area'));
});
