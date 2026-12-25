import { assert, it } from '@effect/vitest';
import { withDots } from '@rasm/web-charts/with-dots';
import { dot } from '@tanstack/charts/dot';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { createChartScene, defineChart } from '@tanstack/charts/scene';
import type { SceneNode } from '@tanstack/charts/types';
import { symbolDiamond } from 'd3-shape';
import { Array, Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const leavesOf = (nodes: readonly SceneNode[]): readonly SceneNode[] => nodes.flatMap((node) => (node.kind === 'group' ? leavesOf(node.children) : [node]));

// --- [TESTS] ---------------------------------------------------------------------------

it.prop(
    'inks a place the more the more marks lie on it, in any shape, and never one below the share a mark alone keeps',
    { counts: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 400 }))).check(Schema.isMinLength(2), Schema.isMaxLength(6)), alone: Schema.Finite.check(Schema.isBetween({ minimum: 0.2, maximum: 0.9 })) },
    ({ counts, alone }) => {
        const rows = counts.flatMap((count, place) => Array.makeBy(count, (id) => ({ id: `${place} ${id}`, place })));
        const crowded = withDots(dot(rows, { x: 'place', y: () => 0, key: 'id', r: 4 }), { sparseOpacity: alone, symbol: () => symbolDiamond });
        const { nodes } = createChartScene(defineChart({ marks: [crowded], scales: { x: { scale: scaleLinear }, y: { scale: scaleLinear } } }), { width: 600, height: 200 });
        const marks = leavesOf(nodes).flatMap((leaf) => ('interaction' in leaf && leaf.interaction.point !== undefined ? [{ place: leaf.interaction.point.xValue, strength: leaf.style?.fillOpacity ?? 1 }] : []));
        const places = Array.sortWith(
            counts.map((count, place) => ({ count, ink: 1 - Number.multiplyAll(marks.filter((mark) => mark.place === place).map(({ strength }) => 1 - strength)) })),
            ({ count }) => count,
            Number.Order,
        );

        assert.lengthOf(marks, rows.length);
        assert.isAtLeast(places[0]?.ink ?? 0, alone * 0.99);
        Array.zip(places, places.slice(1)).forEach(([fewer, more]) => {
            assert.strictEqual(Math.sign(Number.round(more.ink - fewer.ink, 6)), Math.sign(more.count - fewer.count));
        });
    },
);
