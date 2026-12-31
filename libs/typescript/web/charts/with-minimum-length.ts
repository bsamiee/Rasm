import type { ChartMark, ChartPoint, ChartValue, MarkRenderContext, SceneNode, SceneRect } from '@tanstack/charts/types';
import { pairs } from 'd3-array';
import { Array, Number } from 'effect';
import { redraw } from '#/scene/redraw';

// --- [VALUES] --------------------------------------------------------------------------

const TOUCHING = 0.01;

// --- [OPERATIONS] ----------------------------------------------------------------------

const forwardOf = (axis: 'x' | 'y', { scales }: MarkRenderContext) => {
    const { domain = [], map } = scales[axis] ?? {};
    const [first = 0, last = 1] = domain.map(globalThis.Number);
    return map === undefined ? { x: 1, y: -1 }[axis] : Math.sign((map(last) - map(first)) * (last - first));
};

const measure = (rect: SceneRect, point: ChartPoint, surface: MarkRenderContext) => {
    const [axis, side, from] = rect.insetAxis === 'y' ? (['x', 'width', rect.y] as const) : (['y', 'height', rect.x] as const);
    const low = rect[axis];
    const size = rect[side];
    const direction = size === 0 ? forwardOf(axis, surface) : Math.sign(point[axis] - low - size / 2);
    return { rect, point, axis, side, size, direction, column: `${from}:${direction}`, foot: direction > 0 ? low : low + size };
};

const share = (sizes: readonly number[], least: number) => {
    const whole = Number.sumAll(sizes);
    const floor = Math.min(least, whole / sizes.length);
    const settle = (raised: ReadonlySet<number>): readonly number[] => {
        const rest = Number.sumAll(sizes.filter((_size, index) => !raised.has(index)));
        const next = sizes.map((size, index) => (raised.has(index) ? floor : (size * (whole - floor * raised.size)) / rest));
        const shortIndexes = new Set(next.flatMap((size, index) => (raised.has(index) || size < floor ? [index] : [])));
        return shortIndexes.size === raised.size ? next : settle(shortIndexes);
    };
    return settle(new Set());
};

const lengthen = (siblings: readonly SceneNode[], { least, zero }: { readonly least: number; readonly zero: number }, surface: MarkRenderContext) => {
    const bars = siblings.flatMap((node) => (node.kind === 'rect' && node.interaction?.point !== undefined && (node.insetAxis === 'x' || node.insetAxis === 'y') ? [measure(node, node.interaction.point, surface)] : []));
    const lengthenedBars = Object.values(Array.groupBy(bars, ({ column }) => column)).flatMap((column) => {
        const visibleBars = Array.sortWith(column, ({ foot, direction }) => foot * direction, Number.Order).filter(({ size }) => size > 0);
        const isStack = visibleBars.length > 1 && pairs(visibleBars).every(([below, above]) => Math.abs(below.foot + below.size * below.direction - above.foot) < TOUCHING);
        const sizes = isStack
            ? share(
                  visibleBars.map(({ size }) => size),
                  least,
              )
            : visibleBars.map(({ size }) => Math.max(size, least));
        const [, grown] = Array.mapAccum(Array.zip(visibleBars, sizes), visibleBars[0]?.foot ?? 0, (end, [bar, size]) => {
            const foot = isStack ? end : bar.foot;
            return [foot + size * bar.direction, { bar, size, foot }] as const;
        });
        const lengths = visibleBars.length === 0 ? column.map((bar) => ({ bar, size: zero, foot: bar.foot })) : grown;
        return lengths.map(({ bar: { rect, point, axis, side, direction }, size, foot }): readonly [string, SceneRect] => {
            const end = foot + size * direction;
            return [rect.key, { ...rect, [axis]: Math.min(foot, end), [side]: size, interaction: { point: { ...point, [axis]: end }, ...(rect.interaction?.affinity !== undefined && { affinity: rect.interaction.affinity }) } }];
        });
    });
    const barsByKey = new Map(lengthenedBars);
    return siblings.map((node) => barsByKey.get(node.key) ?? node);
};

const withMinimumLength = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string>(
    mark: ChartMark<D, X, Y, SX, SY, XId, YId>,
    { least = 3, zero = 1 }: { readonly least?: number; readonly zero?: number } = {},
): ChartMark<D, X, Y, SX, SY, XId, YId> => redraw(mark, ({ mapSiblings, render, surface }) => mapSiblings(render(surface), (siblings) => lengthen(siblings, { least, zero }, surface)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { withMinimumLength };
