import { isResponsiveChartDefinition } from '@tanstack/charts/runtime';
import { createChartScene, defaultChartTheme } from '@tanstack/charts/scene';
import type { ChartDefinition, ChartTextMeasurer, ChartValue, SceneNode } from '@tanstack/charts/types';
import { Array, Number, Record } from 'effect';
import type { ChartContext } from '#/context';
import { presentScale } from '#/scene/scale';
import { SceneSeries } from '#/scene/series';

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (node: SceneNode): number => (node.kind === 'group' ? Number.sumAll((node.focus === undefined ? node.children : []).map(elements)) : 1);

const compileScene = <D, X extends ChartValue, Y extends ChartValue>(source: ChartDefinition<D, X, Y>, { width, height, measureText }: { readonly width: number; readonly height: number; readonly measureText?: ChartTextMeasurer }, { format, theme, direction, budget }: (typeof ChartContext.Environment)['Type']) => {
    const defaultTheme = { ...defaultChartTheme, foreground: theme.foreground, muted: theme.muted, grid: theme.grid, background: 'transparent', palette: theme.categorical };
    const definition = isResponsiveChartDefinition(source) ? { ...source, ...source.chart({ width, height, defaultTheme }) } : source;
    const compiled = createChartScene({ ...definition, scales: Record.map(definition.scales, (scale) => (scale === null ? null : presentScale(scale, format, theme.grid))) }, { width, height }, { defaultTheme, typography: { direction }, ...(measureText !== undefined && { measureText }) });
    const series = new SceneSeries(compiled.colors);
    const slotted = <A>(list: readonly A[], name: string) => list[series.slot(name) ?? list.length];
    const nodes = theme.dashes.length === 0 ? compiled.nodes : series.restyle(compiled.nodes, (leaf, name) => (leaf.kind === 'polyline' && leaf.style?.strokeDasharray === undefined ? { strokeDasharray: slotted(theme.dashes, name) ?? '' } : {}));
    const scene = { ...compiled, nodes };
    const cut = nodes.findLastIndex((node) => elements(node) > budget) + 1;
    const patterned = (leaf: SceneNode, name: string) => (leaf.style?.fill !== 'none' && leaf.kind !== 'label' && slotted(theme.patterns, name) !== undefined ? { fill: `url(#pattern-${series.slot(name)})` } : {});
    const [below, rest] = Array.splitWhere(nodes.slice(cut), ({ key }) => key === 'marks');
    const [marks, above] = Array.splitAt(rest, 1);
    return { definition, scene, series, raster: cut === 0 ? null : { ...scene, nodes: nodes.slice(0, cut), focusGuides: [] }, below, marks: theme.patterns.length === 0 ? marks : series.restyle(marks, patterned), above };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileScene };
