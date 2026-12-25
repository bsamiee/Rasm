import type { ChartMark, ChartPoint, ChartValue, SceneDot, SceneNode } from '@tanstack/charts/types';
import { type SymbolType, symbol } from 'd3-shape';
import { Match, UndefinedOr } from 'effect';
import { ownersOf } from '#/scene/owners';

// --- [OPERATIONS] ----------------------------------------------------------------------

const drawSymbol = ({ x, y, radius, key, ...dot }: SceneDot, type: SymbolType): SceneNode => {
    const corners = [
        [-radius, -radius],
        [radius, -radius],
        [radius, radius],
        [-radius, radius],
    ] as const;
    return { kind: 'group', key, translateX: x, translateY: y, children: [{ ...dot, kind: 'area', key: `${key}:symbol`, points: corners, path: symbol(type, Math.PI * radius ** 2)() ?? '' }] };
};

const reshape = (nodes: readonly SceneNode[], shape: (point: ChartPoint | undefined) => SymbolType | undefined): readonly SceneNode[] =>
    nodes.map((node) =>
        Match.value(node).pipe(
            Match.when({ kind: 'group' }, (group) => ({ ...group, children: reshape(group.children, shape) })),
            Match.when({ kind: 'dot' }, (dot) => UndefinedOr.match(shape(ownersOf(dot)[0]), { onUndefined: () => dot, onDefined: (type) => drawSymbol(dot, type) })),
            Match.orElse((other) => other),
        ),
    );

const withSymbol = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string>(mark: ChartMark<D, X, Y, SX, SY, XId, YId>, shape: (point: ChartPoint<D, X, Y> | undefined) => SymbolType | undefined): ChartMark<D, X, Y, SX, SY, XId, YId> => ({
    ...mark,
    initialize: (context) => {
        const initialized = mark.initialize(context);
        const { render, resolveLayout } = initialized;
        const redraw = (draw: typeof render) => (surface: Parameters<typeof render>[0]) => {
            const scene = draw(surface);
            return { ...scene, nodes: reshape(scene.nodes, (point) => shape([point].find((own): own is ChartPoint<D, X, Y> => own?.markId === initialized.id))) };
        };
        return { ...initialized, render: redraw(render), ...(resolveLayout !== undefined && { resolveLayout: (layout) => ({ ...resolveLayout(layout), render: redraw(resolveLayout(layout).render) }) }) };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { withSymbol };
