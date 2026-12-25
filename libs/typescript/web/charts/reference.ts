import { createMarkWithScaleValues } from '@tanstack/charts/mark/scale-values';
import type { ChartMark, ChartValue, MarkRenderContext, ResolvedScale, SceneLabel, SceneNode, SceneStyle } from '@tanstack/charts/types';
import { Array, Match, Number, Predicate } from 'effect';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';

// --- [TYPES] ---------------------------------------------------------------------------

type Extent<Value> = Value | readonly [from: Value | null, to: Value | null];

interface Reference<X extends ChartValue, Y extends ChartValue, XScale extends string, YScale extends string> extends SceneStyle {
    readonly x?: Extent<X>;
    readonly y?: Extent<Y>;
    readonly label?: string;
    readonly inView?: boolean;
    readonly fontSize?: number;
    readonly radius?: number;
    readonly xScale?: XScale;
    readonly yScale?: YScale;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPair = <Value>(extent: Extent<Value> | undefined): extent is readonly [Value | null, Value | null] => Array.isArray(extent);

const valuesOf = <Value>(extent: Extent<Value> | undefined): readonly Value[] => (isPair(extent) ? extent : [extent]).filter(Predicate.isNotNullish);

const spanOf = (extent: Extent<ChartValue> | undefined, scale: ResolvedScale | undefined, [low, high]: readonly [number, number]) => {
    const place = (value: unknown) => (scale?.viewport?.map ?? scale?.map)?.(value) ?? Number.Number.NaN;
    const rises = place(scale?.domain[0]) <= place(scale?.domain.at(-1));
    const edges = rises ? [low, high] : [high, low];
    const ends = (isPair(extent) ? extent : [extent, extent]).map((value, index) => (value === null || value === undefined ? (edges[index] ?? low) : place(value)));
    const half = isPair(extent) ? (scale?.bandwidth ?? 0) / 2 : 0;
    const from = Number.ReducerMin.combineAll(ends) - half;
    const to = Number.ReducerMax.combineAll(ends) + half;
    const clamp = Number.clamp({ minimum: low, maximum: high });
    return { low: clamp(from), high: clamp(to), past: Math.sign(Math.min(0, to - low) + Math.max(0, from - high)), known: !globalThis.Number.isNaN(from) };
};

const write = (label: string, { x, y }: Readonly<Record<'x' | 'y', ReturnType<typeof spanOf>>>, { chart, layout }: MarkRenderContext, fontSize: number): Omit<SceneLabel, 'key'> => {
    const gap = fontSize / 3;
    const right = chart.x + chart.width;
    const bottom = chart.y + chart.height;
    const toLeft = layout.typography?.direction === 'rtl';
    const anchorAt = (side: 'left' | 'right') => ((side === 'left') === toLeft ? 'end' : 'start');
    const arrow = [
        { sign: '↑ ', past: y.past < 0 },
        { sign: '↓ ', past: y.past > 0 },
        { sign: '← ', past: x.past < 0 },
        { sign: '→ ', past: x.past > 0 },
    ].find(({ past }) => past);
    const zone = x.high > x.low && y.high > y.low;
    const { text } = fitText(`${arrow?.sign ?? ''}${label}`, { width: (zone ? x.high - x.low : chart.width) - 2 * gap, lines: zone ? 2 : 1, measure: (line) => measureLabel(layout, { x: 0, y: 0, text: line, fontSize }).width });
    const { width, height } = measureLabel(layout, { x: 0, y: 0, text, fontSize });
    const upright = x.high === x.low;
    const fitsRight = x.high + gap + width <= right;
    const fitsAbove = y.low - gap - height >= chart.y;
    const beside = upright && y.past === 0;
    const left = beside ? x.high + gap : x.low + gap;
    const end = beside ? x.low - gap : x.high - gap;
    const starts = beside ? fitsRight : zone !== toLeft && (zone || toLeft);
    const side = starts ? 'left' : 'right';
    const above = !zone && !upright && y.past !== -1 && (fitsAbove || y.past === 1);
    return { kind: 'label', x: side === 'left' ? left : end, y: above ? Math.min(y.low, bottom) - gap : y.low + gap, text, anchor: anchorAt(side), baseline: above ? 'auto' : 'hanging', fontSize };
};

const reference = <X extends ChartValue = never, Y extends ChartValue = never, XScale extends string = 'x', YScale extends string = 'y'>({
    x: xExtent,
    y: yExtent,
    label,
    inView = false,
    fontSize = 12,
    radius = fontSize / 3,
    xScale,
    yScale,
    ...style
}: Reference<X, Y, XScale, YScale>): ChartMark<never, never, never, X, Y, XScale, YScale> =>
    createMarkWithScaleValues(({ markIndex }) => {
        const id = `reference-${markIndex}`;
        const xId = xScale ?? 'x';
        const yId = yScale ?? 'y';
        return {
            id,
            channels: { ...(xExtent !== undefined && { x: { scale: xId, values: inView ? valuesOf(xExtent) : [] } }), ...(yExtent !== undefined && { y: { scale: yId, values: inView ? valuesOf(yExtent) : [] } }) },
            render: (context) => {
                const { chart, scales, theme } = context;
                const x = spanOf(xExtent, scales[xId], [chart.x, chart.x + chart.width]);
                const y = spanOf(yExtent, scales[yId], [chart.y, chart.y + chart.height]);
                const line = { stroke: theme.muted, strokeWidth: 1, strokeDasharray: '4 4', ...style };
                const shape = Match.value({ wide: x.high > x.low, high: y.high > y.low }).pipe(
                    Match.withReturnType<SceneNode>(),
                    Match.when({ wide: true, high: true }, () => ({ kind: 'rect', key: `${id}:shape`, x: x.low, y: y.low, width: x.high - x.low, height: y.high - y.low, style: { fill: theme.muted, fillOpacity: 0.12, ...style } })),
                    Match.when({ wide: false, high: false }, () => ({ kind: 'dot', key: `${id}:shape`, x: x.low, y: y.low, radius, style: { fill: theme.muted, ...style } })),
                    Match.orElse(() => ({ kind: 'rule', key: `${id}:shape`, x1: x.low, x2: x.high, y1: y.high, y2: y.low, style: line })),
                );
                const words: readonly SceneNode[] = label === undefined ? [] : [{ kind: 'group', key: `${id}:name`, className: 'ts-chart__text', children: [{ ...write(label, { x, y }, context, fontSize), key: `${id}:label`, style: { fill: theme.foreground } }] }];
                const children = x.past === 0 && y.past === 0 ? [shape, ...words] : words;
                return { nodes: [{ kind: 'group', key: id, className: 'ts-chart__reference', ariaHidden: true, children: x.known && y.known ? children : [] }] };
            },
        };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { reference };
