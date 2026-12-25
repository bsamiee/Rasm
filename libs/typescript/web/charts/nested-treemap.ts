import { createMarkWithScaleValues } from '@tanstack/charts/mark/scale-values';
import type { ChartMark, ChartMarkStateContext, ChartPoint, SceneNode } from '@tanstack/charts/types';
import { type HierarchyRectangularNode, treemap, treemapSquarify } from 'd3-hierarchy';
import { Array, Record } from 'effect';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';
import { Parts, type TreeNode, type TreeOptions } from '#/scene/parts';
import type { ChartTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const related = (one: TreeNode<unknown>, other: TreeNode<unknown>) => one.id === other.id || one.ancestorIds.includes(other.id) || other.ancestorIds.includes(one.id);

const nestedTreemap = <Row extends object>(
    rows: readonly Row[],
    {
        theme,
        detail,
        sort = (one, other) => (other.value ?? 0) - (one.value ?? 0),
        levels = Infinity,
        tile = treemapSquarify,
        fontSize = 12,
        gap = 2,
        radius = 2,
        ...options
    }: TreeOptions<Row> & { readonly theme: ChartTheme; readonly detail?: (node: TreeNode<Row>) => string; readonly levels?: number; readonly tile?: typeof treemapSquarify; readonly fontSize?: number; readonly gap?: number; readonly radius?: number },
): ChartMark<TreeNode<Row>, string, number, never, never> => {
    const { opened, branches, branchNames, titleOf, nodeOf, isListed } = Parts.tree(rows, { ...options, sort });
    const strip = fontSize * 1.5;
    const headed = ({ depth, x0, x1, y0, y1 }: Pick<HierarchyRectangularNode<unknown>, 'depth' | 'x0' | 'x1' | 'y0' | 'y1'>) => depth < levels && Math.min(x1 - x0, y1 - y0) >= 2 * strip;

    return createMarkWithScaleValues<TreeNode<Row>, string, number, never, never>(({ markIndex }) => {
        const id = `treemap-${markIndex}`;
        return {
            id,
            channels: {},
            seriesFromColor: true,
            resolveLayout: ({ chart, layout }) => {
                const mirrored = layout.typography?.direction === 'rtl';
                const sized = (text: string, fontWeight = 400) => measureLabel(layout, { x: 0, y: 0, text, fontSize, fontWeight }).width;
                const boxed = treemap<NonNullable<typeof opened>['data']>()
                    .size([chart.width, chart.height])
                    .tile(tile)
                    .round(true)
                    .paddingInner(gap)
                    .paddingOuter(({ depth }) => (depth === 0 ? 0 : gap))
                    .paddingTop((node) => Math.min(node.depth, 1) * (headed(node) ? strip : gap));
                const laid = opened === null ? [] : Array.zip(boxed(opened.copy()).descendants(), opened.descendants()).filter(([{ depth }, node]) => (depth > 0 || node.children === undefined) && depth <= levels && isListed(node));
                const visibleIds = new Set(laid.map(([, { id: key }]) => key));
                const keyOf = (node: { readonly id?: string | undefined } | null | undefined) => (node?.id === undefined || !visibleIds.has(node.id) ? undefined : `${id}:${node.id}`);
                const boxes = laid.map(([box, node]) => {
                    const { x0, x1, y0, y1, depth } = box;
                    const { children } = node;
                    const above = node.ancestors().slice(1);
                    const datum = nodeOf(node);
                    const siblings = (node.parent?.children ?? []).filter((sibling) => visibleIds.has(sibling.id));
                    const index = siblings.indexOf(node);
                    const before = keyOf(siblings[index - 1]);
                    const after = keyOf(siblings[index + 1]);
                    const steps = Record.map({ ArrowLeft: mirrored ? after : before, ArrowRight: mirrored ? before : after, ArrowUp: keyOf(node.parent), ArrowDown: keyOf(children?.[0]) }, (step) => step ?? keyOf(node));
                    return { datum, steps, title: [...above.slice(0, Math.max(0, depth - 1)).toReversed(), node].map(titleOf).join(' / '), headed: headed(box), tile: children === undefined || depth === levels, x: chart.x + (mirrored ? chart.width - x1 : x0), y: chart.y + y0, width: x1 - x0, height: y1 - y0 };
                });
                return {
                    channels: { color: { scale: 'color', values: branches } },
                    states: { data: [], definitions: [{ when: ({ datum, focus }: ChartMarkStateContext<TreeNode<Row>>) => !related(focus.primary.datum, datum), style: { opacity: theme.dimmedOpacity } }] },
                    render: ({ color }) => {
                        const tiles = boxes.map(({ datum, steps, title, headed: isHeaded, tile: solid, x, y, width, height }, datumIndex) => {
                            const group = branchNames.get(datum.id) ?? datum.name;
                            const point: ChartPoint<TreeNode<Row>, string, number> & { readonly steps: typeof steps } = {
                                steps,
                                key: `${id}:${datum.id}`,
                                markId: id,
                                group,
                                groupLabel: group,
                                datum,
                                datumIndex,
                                xValue: title,
                                yValue: datum.value,
                                x: x + width / 2,
                                y: solid ? y + height / 2 : y + strip / 2,
                                color: color(group),
                            };
                            const inset = fontSize / 3;
                            const labelAt = (text: string, line: number, fontWeight: number): readonly SceneNode[] =>
                                text === ''
                                    ? []
                                    : [
                                          {
                                              kind: 'label',
                                              key: `${point.key}:${line}`,
                                              x: mirrored ? x + width - inset : x + inset,
                                              y: y + inset + line * strip,
                                              text,
                                              anchor: 'start',
                                              baseline: 'hanging',
                                              fontSize,
                                              fontWeight,
                                              pointOwner: point,
                                              style: { fill: solid ? `contrast-color(${point.color})` : theme.foreground, stroke: 'none' },
                                          },
                                      ];
                            const lines = Math.floor((height - inset) / strip);
                            const fittedName = fitText(datum.name, { width: width - 2 * inset, measure: (line) => sized(line, 600) });
                            const legible = fittedName.whole || 2 * fittedName.text.length > datum.name.length;
                            const second = solid && lines > 1 && detail !== undefined ? detail(datum) : '';
                            return {
                                point,
                                nodes:
                                    width === 0 || height === 0
                                        ? []
                                        : [
                                              { kind: 'rect' as const, key: point.key, x, y, width, height, radius, interaction: { point }, style: { fill: point.color, fillOpacity: solid ? 1 : theme.dimmedOpacity } },
                                              ...((solid ? lines > 0 : isHeaded) && legible ? [...labelAt(fittedName.text, 0, 600), ...labelAt(sized(second) <= width - 2 * inset ? second : '', 1, 400)] : []),
                                          ],
                            };
                        });
                        return { points: tiles.map(({ point }) => point), nodes: [{ kind: 'group', key: id, className: 'ts-chart__treemap ts-chart__rect ts-chart__text', ariaHidden: true, children: tiles.flatMap(({ nodes }) => nodes) }] };
                    },
                };
            },
        };
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { nestedTreemap };
