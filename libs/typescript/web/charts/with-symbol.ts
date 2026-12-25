import type { ChartMark, ChartPoint, ChartValue, SceneDot, SceneNode } from '@tanstack/charts/types';
import { type SymbolType, symbol } from 'd3-shape';
import { UndefinedOr } from 'effect';
import { redraw } from '#/scene/redraw';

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

const withSymbol = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string>(mark: ChartMark<D, X, Y, SX, SY, XId, YId>, shape: (point: ChartPoint<D, X, Y> | undefined) => SymbolType | undefined): ChartMark<D, X, Y, SX, SY, XId, YId> =>
    redraw(mark, ({ mapSiblings, pointsOf, render, surface }) => mapSiblings(render(surface), (siblings) => siblings.map((node) => (node.kind === 'dot' ? UndefinedOr.match(shape(pointsOf(node)[0]), { onUndefined: () => node, onDefined: (type) => drawSymbol(node, type) }) : node))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { withSymbol };
