import type { ChartMark, ChartPoint, ChartValue, SceneDot, SceneNode } from '@tanstack/charts/types';
import { type SymbolType, symbol } from 'd3-shape';
import { Array, Number, Result, UndefinedOr } from 'effect';
import { redraw } from '#/scene/redraw';

// --- [VALUES] --------------------------------------------------------------------------

const SHADE = 1 / 256;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fadeCrowded = (dots: readonly SceneDot[], sparseOpacity: number): readonly SceneDot[] => {
    const side = (2 * Number.sumAll(dots.map(({ radius }) => radius))) / dots.length;
    const cells = Object.values(Array.groupBy(dots, ({ x, y }) => `${Math.floor(x / side)} ${Math.floor(y / side)}`));
    const largestCell = Number.ReducerMax.combineAll(cells.map(({ length }) => length));
    const faded = cells.flatMap((cell) => {
        const ink = 1 - (1 - sparseOpacity) * (1 - Math.log1p(cell.length) / Math.log1p(largestCell));
        const strength = Math.max(SHADE, 1 - (1 - ink * (1 - SHADE)) ** (1 / cell.length));
        return cell.map((dot) => ({ ...dot, style: { ...dot.style, fillOpacity: strength * (dot.style?.fillOpacity ?? 1), strokeOpacity: strength * (dot.style?.strokeOpacity ?? 1) } }));
    });
    return Array.sortWith(faded, ({ radius }) => -radius, Number.Order);
};

const drawSymbol = ({ x, y, radius, key, ...dot }: SceneDot, type: SymbolType): SceneNode => {
    const corners = [
        [-radius, -radius],
        [radius, -radius],
        [radius, radius],
        [-radius, radius],
    ] as const;
    return { kind: 'group', key, translateX: x, translateY: y, children: [{ ...dot, kind: 'area', key: `${key}:symbol`, points: corners, path: symbol(type, Math.PI * radius ** 2)() ?? '' }] };
};

const withDots = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string>(
    mark: ChartMark<D, X, Y, SX, SY, XId, YId>,
    options: { readonly symbol?: (point: ChartPoint<D, X, Y> | undefined) => SymbolType | undefined; readonly sparseOpacity?: number },
): ChartMark<D, X, Y, SX, SY, XId, YId> =>
    redraw(mark, ({ mapSiblings, pointsOf, render, surface }) =>
        mapSiblings(render(surface), (siblings) => {
            const [dots, others] = Array.partition(siblings, (node) => (node.kind === 'dot' ? Result.succeed(node) : Result.fail(node)));
            const visibleDots = options.sparseOpacity === undefined ? dots : fadeCrowded(dots, options.sparseOpacity);
            return [...others, ...visibleDots.map((dot) => UndefinedOr.match(options.symbol?.(pointsOf(dot)[0]), { onUndefined: () => dot, onDefined: (type) => drawSymbol(dot, type) }))];
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { withDots };
