import type { ChartMark, ChartPoint, ChartValue, MarkRenderContext, MarkScene, SceneNode } from '@tanstack/charts/types';
import { ownersOf } from '#/scene/owners';

// --- [OPERATIONS] ----------------------------------------------------------------------

const leavesOf = (nodes: readonly SceneNode[]): readonly SceneNode[] => nodes.flatMap((node) => (node.kind === 'group' ? leavesOf(node.children) : [node]));

const redraw = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string, E = D, U extends ChartValue = X, V extends ChartValue = Y>(
    { initialize, motion, renderer }: ChartMark<D, X, Y, SX, SY, XId, YId>,
    change: (drawing: {
        readonly id: string;
        readonly surface: MarkRenderContext;
        readonly render: (surface: MarkRenderContext) => MarkScene<D, X, Y>;
        readonly pointsOf: (node: SceneNode) => readonly ChartPoint<D, X, Y>[];
        readonly mapSiblings: (scene: MarkScene<D, X, Y>, each: (siblings: readonly SceneNode[]) => readonly SceneNode[]) => MarkScene<D, X, Y>;
    }) => MarkScene<E, U, V>,
): ChartMark<E, U, V, SX, SY, XId, YId> => ({
    ...(motion !== undefined && { motion }),
    ...(renderer !== undefined && { renderer }),
    initialize: (context) => {
        const { resolveLayout, ...initialized } = initialize(context);
        const { id } = initialized;
        const pointsOf = (node: SceneNode) => ownersOf(node).filter((point): point is ChartPoint<D, X, Y> => point.markId === id || point.markId.startsWith(`${id}:`));
        const mapSiblings = (scene: MarkScene<D, X, Y>, each: (siblings: readonly SceneNode[]) => readonly SceneNode[]): MarkScene<D, X, Y> => {
            const inward = (nodes: readonly SceneNode[]): readonly SceneNode[] => each(nodes.map((node) => (node.kind === 'group' ? { ...node, children: inward(node.children) } : node)));
            const nodes = inward(scene.nodes);
            const placed = new Map(leavesOf(nodes).flatMap((leaf) => pointsOf(leaf).map((point) => [point.key, point])));
            return { ...scene, nodes, ...(scene.points !== undefined && { points: scene.points.map((point) => placed.get(point.key) ?? point) }) };
        };
        const redrawn = ({ render, ...rest }: ReturnType<NonNullable<typeof resolveLayout>>) => ({ ...rest, render: (surface: MarkRenderContext) => change({ id, surface, render, pointsOf, mapSiblings }) });
        return { ...initialized, ...redrawn(initialized), ...(resolveLayout !== undefined && { resolveLayout: (layout) => redrawn(resolveLayout(layout)) }) };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { redraw };
