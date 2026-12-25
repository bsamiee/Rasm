import { isResponsiveChartDefinition } from '@tanstack/charts/runtime';
import { createChartScene, defaultChartTheme } from '@tanstack/charts/scene';
import type { ChartDefinition, ChartTextMeasurer, ChartValue, SceneNode } from '@tanstack/charts/types';
import { Array, Match, Number, Record, Schema } from 'effect';
import { ChartInspection } from '#/inspection';
import type { ChartProvider } from '#/provider';
import { presentScale } from '#/scene/scale';
import { SceneSeries } from '#/scene/series';

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const elements = (node: SceneNode): number => (node.kind === 'group' ? Number.sumAll((node.focus === undefined ? node.children : []).map(elements)) : 1);

const compileScene = <D, X extends ChartValue, Y extends ChartValue>(source: ChartDefinition<D, X, Y>, { width, height, measureText }: { readonly width: number; readonly height: number; readonly measureText?: ChartTextMeasurer }, { format, theme, direction, markBudget }: (typeof ChartProvider.Environment)['Type']) => {
    const defaultTheme = { ...defaultChartTheme, foreground: theme.foreground, muted: theme.muted, grid: theme.grid, background: 'transparent', palette: theme.categorical };
    const definition = isResponsiveChartDefinition(source) ? { ...source, ...source.chart({ width, height, defaultTheme }) } : source;
    const held = definition.marks.map((mark, markIndex) => mark.initialize({ markIndex }));
    const marksOf = definition.marks.map((mark, index) => ({ ...mark, initialize: () => held[index] ?? mark.initialize({ markIndex: index }) }));
    const compiled = createChartScene({ ...definition, marks: marksOf, scales: Record.map(definition.scales, (scale) => (scale === null ? null : presentScale(scale, format, theme.grid))) }, { width, height }, { defaultTheme, typography: { direction }, ...(measureText !== undefined && { measureText }) });
    const series = new SceneSeries(compiled.colors);
    const slotted = <A>(list: readonly A[], name: string) => list[series.slot(name) ?? list.length];
    const nodes = theme.dashes.length === 0 ? compiled.nodes.map(lone) : series.restyle(compiled.nodes.map(lone), (leaf, name) => (leaf.kind === 'polyline' && leaf.style?.strokeDasharray === undefined ? { strokeDasharray: slotted(theme.dashes, name) ?? '' } : {}));
    const scene = { ...compiled, nodes };
    const cut = nodes.findLastIndex((node) => elements(node) > markBudget) + 1;
    const patterned = (leaf: SceneNode, name: string) => (leaf.style?.fill !== 'none' && leaf.kind !== 'label' && slotted(theme.patterns, name) !== undefined ? { fill: `url(#pattern-${series.slot(name)})` } : {});
    const [below, rest] = Array.splitWhere(nodes.slice(cut), ({ key }) => key === 'marks');
    const [marks, above] = Array.splitAt(rest, 1);
    const positions = (axis: 'x' | 'y') => held.flatMap(({ channels: { x, y } }) => (x === undefined || y === undefined ? [] : { x, y }[axis].values.filter(Schema.is(ChartInspection.Value))));
    return { definition, positions, scene, series, raster: cut === 0 ? null : { ...scene, nodes: nodes.slice(0, cut), focusGuides: [] }, below, marks: theme.patterns.length === 0 ? marks : series.restyle(marks, patterned), above };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileScene };
