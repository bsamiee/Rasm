import { isResponsiveChartDefinition } from '@tanstack/charts/runtime';
import { createChartScene, defaultChartTheme } from '@tanstack/charts/scene';
import type { ChartBounds, ChartDefinition, ChartTextMeasurer, ChartValue, InitializedMark, MarkRenderContext, MarkResolvedLayoutContext, SceneGroup, SceneNode, StaticChartDefinition } from '@tanstack/charts/types';
import { Array, Match, Number, Predicate, Record, Schema } from 'effect';
import { ChartInspection } from '#/inspection';
import type { ChartProvider } from '#/provider';
import { presentScale } from '#/scene/scale';
import { SceneSeries } from '#/scene/series';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = ['x', 'y'] as const;

const LENGTH = { x: 'width', y: 'height' } as const;

const EDGE = 0.5;

const SAME_PLACE = 10_000;

const BAR_SHARE = 0.8;

const DASHES = ['', '8 5', '1 5', '10 5 1 5'];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGE]

const isCallable = (value: unknown): value is () => unknown => Predicate.isFunction(value);

const baseOf = (scale: unknown) => {
    const made = isCallable(scale) && !('copy' in scale) ? scale() : scale;
    return Predicate.hasProperty(made, 'base') && isCallable(made.base) ? [globalThis.Number(made.base())] : [];
};

const nearestZero = (values: readonly unknown[]) => Array.sortWith(values.map(globalThis.Number), Math.abs, Number.Order).find((value) => value !== 0) ?? 1;

const powerBelow = (values: readonly unknown[], base: number) => {
    const least = nearestZero(values);
    return Math.sign(least) * base ** (Math.ceil(Number.round(Math.log(Math.abs(least)) / Math.log(base), 9)) - 1);
};

const widthOf = (positions: readonly number[]) => {
    const sorted = Array.sort(new Set(positions), Number.Order);
    const distances = Array.zip(sorted, sorted.slice(1)).map(([before, after]) => after - before);
    const apart = distances.filter((distance) => distance > Number.ReducerMax.combineAll(distances) / SAME_PLACE);
    return apart.length === distances.length ? 0 : Number.ReducerMin.combineAll(apart) * BAR_SHARE;
};

const viewOf = (channels: InitializedMark['channels'], { chart, surface, scales }: MarkRenderContext, clip = false): ChartBounds | undefined => {
    const along = (axis: 'x' | 'y') => {
        const { scale: id = '', values = [] } = channels[axis] ?? {};
        const { [id]: scale } = scales;
        const start = chart[axis] - (scale?.viewport?.translate ?? 0);
        const end = start + chart[LENGTH[axis]];
        const cuts = scale !== undefined && (clip || values.map(scale.map).some((at) => Math.abs(at - Number.clamp(at, { minimum: start, maximum: end })) > EDGE));
        return cuts ? { cuts, start, length: end - start } : { cuts, start: surface[axis], length: surface[LENGTH[axis]] };
    };
    const x = along('x');
    const y = along('y');
    return x.cuts || y.cuts ? { x: x.start, y: y.start, width: x.length, height: y.length } : undefined;
};

const placeMark = (mark: StaticChartDefinition['marks'][number], { clip, scales }: Pick<StaticChartDefinition, 'clip' | 'scales'>): StaticChartDefinition['marks'][number] => ({
    ...mark,
    initialize: (context) => {
        const { render, resolveLayout, ...initialized } = mark.initialize(context);
        const logarithmic = new Map(Object.keys(scales).flatMap((id) => baseOf(scales[id]?.scale).map((base) => [id, base] as const)));
        const channels = Record.map(initialized.channels, (channel) => {
            const base = logarithmic.get(channel.scale ?? '');
            return base === undefined ? channel : { ...channel, includeZero: false, values: [...channel.values.filter((value) => value !== 0), ...(channel.includeZero === true ? [powerBelow(channel.values, base)] : [])] };
        });
        const placed = (draw: typeof render) => (surface: MarkRenderContext) => {
            const grounded = Record.map(surface.scales, (scale) => {
                const ground = logarithmic.has(scale.id) ? nearestZero(scale.domain) : 0;
                const values = Record.values(channels).flatMap((channel) => (channel.scale === scale.id ? channel.values : []));
                return {
                    ...scale,
                    map: (value: unknown) => scale.map(value === 0 ? ground : value),
                    get bandwidth() {
                        return scale.bandwidth || widthOf(values.map(scale.map));
                    },
                };
            });
            const scene = draw({ ...surface, scales: grounded });
            const view = initialized.focus === undefined ? viewOf(channels, surface, clip) : undefined;
            return view === undefined ? scene : { ...scene, nodes: [{ kind: 'group' as const, key: `view:${initialized.id}`, clip: view, children: scene.nodes }] };
        };
        const layout = (resolve: NonNullable<typeof resolveLayout>) => (surface: MarkResolvedLayoutContext) => {
            const { render: draw, ...resolved } = resolve(surface);
            return { ...resolved, render: placed(draw) };
        };
        return { ...initialized, channels, render: placed(render), ...(resolveLayout !== undefined && { resolveLayout: layout(resolveLayout) }) };
    },
});

// --- [VIEW]

const reachOf = (node: SceneNode, axis: 'x' | 'y'): readonly number[] =>
    Match.value(node).pipe(
        Match.discriminatorsExhaustive('kind')({
            group: ({ children, translateX = 0, translateY = 0 }) => children.flatMap((child) => reachOf(child, axis)).map((at) => at + { x: translateX, y: translateY }[axis]),
            rule: (rule) => [rule[`${axis}1`], rule[`${axis}2`]],
            polyline: ({ points }) => points.map(([x, y]) => ({ x, y })[axis]),
            area: ({ points }) => points.map(([x, y]) => ({ x, y })[axis]),
            dot: (dot) => [dot[axis] - dot.radius, dot[axis] + dot.radius],
            rect: (rect) => [rect[axis], rect[axis] + rect[LENGTH[axis]]],
            label: (label) => [label[axis]],
        }),
    );

const spillOf = (unit: SceneNode): number => {
    const { stroke = 'none', strokeWidth = 1 } = unit.style ?? {};
    const outside = stroke === 'none' ? 0 : strokeWidth / 2;
    return Match.value(unit).pipe(
        Match.when({ kind: 'group' }, ({ children }) => Number.ReducerMax.combineAll(AXES.flatMap((axis) => children.flatMap((child) => reachOf(child, axis))).map(Math.abs))),
        Match.when({ kind: 'dot' }, ({ radius }) => radius + outside),
        Match.whenOr({ kind: 'rect' }, { kind: 'area' }, () => 0),
        Match.orElse(() => outside),
    );
};

const isWithin = ({ x, y, width, height }: ChartBounds, along: (axis: 'x' | 'y') => readonly number[]) =>
    Record.every({ x: [x, x + width], y: [y, y + height] } as const, ([start, end], axis) => {
        const reach = along(axis);
        return reach.some((at) => at >= start) && reach.some((at) => at <= end);
    });

const trimGroup = ({ clip, ...group }: SceneGroup, chart: ChartBounds): readonly SceneNode[] => (group.focus !== undefined || clip === undefined || clip === chart ? [{ ...group, children: group.focus === undefined ? trim(group.children, chart) : group.children }] : cutGroup(group, clip));

const cutGroup = (group: SceneGroup, { x, y, width, height }: ChartBounds): readonly SceneNode[] => {
    const spill = Number.ReducerMax.combineAll([0, ...new Set(SceneSeries.unitsOf(group.children).map(spillOf))]);
    const clip = { x: x - spill, y: y - spill, width: width + spill * 2, height: height + spill * 2 };
    const labels = SceneSeries.keep(group.children, (unit) => unit.kind === 'label' && SceneSeries.ownersOf(unit).every((owner) => isWithin({ x, y, width, height }, (axis) => [owner[axis] - EDGE, owner[axis] + EDGE])));
    const shapes = { ...group, clip, children: SceneSeries.keep(group.children, (unit) => unit.kind !== 'label' && isWithin(clip, (axis) => reachOf(unit, axis))) };
    return SceneSeries.unitsOf(labels).length === 0 ? [shapes] : [shapes, { ...group, key: `${group.key}:labels`, children: labels }];
};

const trim = (nodes: readonly SceneNode[], chart: ChartBounds): readonly SceneNode[] => nodes.flatMap((node) => (node.kind === 'group' ? trimGroup(node, chart) : [node]));

// --- [SCENE]

const lone = (node: SceneNode): SceneNode =>
    Match.value(node).pipe(
        Match.when({ kind: 'group' }, (group) => ({ ...group, children: group.children.map(lone) })),
        Match.when({ kind: 'polyline', points: ({ length }) => length === 1 }, ({ path: _path, points, style, ...line }) => ({
            ...line,
            points: points.flatMap(([x, y]) => [[x, y] as const, [x + 0.01, y] as const]),
            style: { ...style, strokeWidth: 3 * (style?.strokeWidth ?? 2), strokeDasharray: '', lineCap: 'round' as const },
        })),
        Match.orElse((other) => other),
    );

const compileScene = <D, X extends ChartValue, Y extends ChartValue>(
    source: ChartDefinition<D, X, Y>,
    { width, height, measureText }: { readonly width: number; readonly height: number; readonly measureText?: ChartTextMeasurer },
    { format, theme, direction, markBudget }: (typeof ChartProvider.Environment)['Type'],
    { hidden = [], live = false }: { readonly hidden?: readonly string[]; readonly live?: boolean } = {},
) => {
    const defaultTheme = { ...defaultChartTheme, foreground: theme.foreground, muted: theme.muted, grid: theme.grid, background: 'transparent', palette: theme.categorical };
    const definition = isResponsiveChartDefinition(source) ? { ...source, ...source.chart({ width, height, defaultTheme }) } : source;
    const initialized = definition.marks.map((mark, markIndex) => placeMark(mark, definition).initialize({ markIndex }));
    const marks = definition.marks.map((mark, index) => ({ ...mark, initialize: () => initialized[index] ?? mark.initialize({ markIndex: index }) }));
    const compiled = createChartScene({ ...definition, marks, scales: Record.map(definition.scales, (scale) => (scale === null ? null : presentScale(scale, format, theme.grid))) }, { width, height }, { defaultTheme, typography: { direction }, ...(measureText !== undefined && { measureText }) });
    const series = new SceneSeries(compiled.colors);
    const { dashes = live ? [] : DASHES, patterns, fade } = theme;
    const nth = (name: string, { length }: { readonly length: number }) => (series.slot(name) ?? 0) % length;
    const dashed = series.restyle(SceneSeries.adopt(trim(compiled.nodes.map(lone), compiled.chart), compiled.points), (leaf, name) => (leaf.kind === 'polyline' && leaf.style?.strokeDasharray === undefined ? { strokeDasharray: dashes[nth(name, dashes)] ?? '' } : {}));
    const isShown = (name = '') => !hidden.includes(name);
    const nodes = SceneSeries.keep(dashed, (unit) => isShown(series.ofNode(unit)));
    const scene = { ...compiled, nodes, points: compiled.points.filter((point) => isShown(series.nameOf(point))) };
    const painted = (list: readonly SceneNode[]) =>
        series.restyle(list, (leaf, name) =>
            Match.value({ filled: leaf.kind !== 'label' && (leaf.style?.fill ?? 'none') !== 'none' && series.slot(name) !== undefined, patterned: patterns.length > 0, faded: fade !== undefined && leaf.kind === 'area' && leaf.interaction?.points !== undefined }).pipe(
                Match.when({ filled: true, patterned: true }, () => ({ fill: `url(#pattern-${nth(name, patterns)})` })),
                Match.when({ filled: true, faded: true }, () => ({ fill: `url(#fade-${series.slot(name)})`, fillOpacity: 1 })),
                Match.orElse(() => ({})),
            ),
        );
    const onCanvas = nodes.findLastIndex((node) => SceneSeries.leavesOf([node]).length > markBudget) + 1;
    const [below, rest] = Array.splitWhere(nodes.slice(onCanvas), ({ key }) => key === 'marks');
    const [plotted, above] = Array.splitAt(rest, 1);
    const { domain, scale } = definition.color ?? {};
    const present = new Set(compiled.points.map((point) => series.nameOf(point)));
    const isStated = domain !== undefined || (scale !== undefined && 'copy' in scale) || present.size === 0;
    const legend = series.legend.filter(({ key }) => isStated || series.slot(key) === undefined || present.has(key));
    const positions = (axis: 'x' | 'y') => initialized.flatMap(({ channels: { x, y } }) => (x === undefined || y === undefined ? [] : { x, y }[axis].values.filter(Schema.is(ChartInspection.Value))));
    return { definition, positions, scene, series, legend, samples: series.samples(painted(dashed)), raster: onCanvas === 0 ? null : { ...scene, nodes: nodes.slice(0, onCanvas), focusGuides: [] }, below, marks: painted(plotted.flatMap((group) => (group.kind === 'group' ? group.children : []))), above };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileScene };
