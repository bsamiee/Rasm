import { createMarkWithScaleValues } from '@tanstack/charts/mark/scale-values';
import type { ChartMark, ChartMarkStateContext, ChartPoint, SceneNode } from '@tanstack/charts/types';
import { type HierarchyRectangularNode, treemap, treemapSquarify } from 'd3-hierarchy';
import { Predicate, Record } from 'effect';
import type { Hierarchy } from '#/hierarchy';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';
import type { ChartTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Tile<Row extends object> = HierarchyRectangularNode<Hierarchy<Row>['root']['data']>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRelated = <Row extends object>(one: Tile<Row>, other: Tile<Row>) =>
    (
        [
            [one, other],
            [other, one],
        ] as const
    ).some(([from, to]) => from.ancestors().some(({ data }) => data.id === to.data.id));

const nestedTreemap = <Row extends object>(
    whole: Hierarchy<Row>,
    {
        theme,
        detail = () => '',
        sort = (one, other) => (other.value ?? 0) - (one.value ?? 0),
        levels = Infinity,
        tile = treemapSquarify,
        fontSize = 12,
        gap = 2,
        radius = 2,
    }: { readonly theme: ChartTheme; readonly detail?: (part: Tile<Row>['data'], share: number) => string; readonly sort?: Parameters<Hierarchy<Row>['root']['sort']>[0]; readonly levels?: number; readonly tile?: typeof treemapSquarify; readonly fontSize?: number; readonly gap?: number; readonly radius?: number },
): ChartMark<Tile<Row>, string, number, never, never> => {
    const strip = fontSize * 1.5;
    const headed = ({ depth, x0, x1, y0, y1 }: Tile<Row>) => depth < levels && Math.min(x1 - x0, y1 - y0) >= 2 * strip;
    const isVisible = ({ depth, children }: Tile<Row>) => (depth > 0 || children === undefined) && depth <= levels;

    return createMarkWithScaleValues<Tile<Row>, string, number, never, never>(({ markIndex }) => {
        const id = `treemap-${markIndex}`;
        return {
            id,
            channels: {},
            seriesFromColor: true,
            resolveLayout: ({ chart, layout }) => {
                const mirrored = layout.typography?.direction === 'rtl';
                const sized = (text: string, fontWeight = 400) => measureLabel(layout, { x: 0, y: 0, text, fontSize, fontWeight }).width;
                const root = treemap<Tile<Row>['data']>()
                    .size([chart.width, chart.height])
                    .tile(tile)
                    .round(true)
                    .paddingInner(gap)
                    .paddingOuter(({ depth }) => (depth === 0 ? 0 : gap))
                    .paddingTop((node) => Math.min(node.depth, 1) * (headed(node) ? strip : gap))(whole.root.copy().sort(sort));
                const boxes = root
                    .descendants()
                    .filter((node) => root.value !== 0 && isVisible(node))
                    .map((node) => {
                        const { x0, x1, y0, y1, depth, children, parent } = node;
                        const siblings = parent?.children ?? [];
                        const index = siblings.indexOf(node);
                        const before = siblings[index - 1];
                        const after = siblings[index + 1];
                        const steps = Record.map({ ArrowLeft: mirrored ? after : before, ArrowRight: mirrored ? before : after, ArrowUp: parent, ArrowDown: children?.[0] }, (step) => `${id}:${(Predicate.isNotNullish(step) && isVisible(step) ? step : node).data.id}`);
                        const title = node.ancestors().slice(0, Math.max(1, depth)).toReversed();
                        return { datum: node, steps, title: title.map(({ data }) => data.name).join(' / '), headed: headed(node), tile: children === undefined || depth === levels, x: chart.x + (mirrored ? chart.width - x1 : x0), y: chart.y + y0, width: x1 - x0, height: y1 - y0 };
                    });
                return {
                    channels: { color: { scale: 'color', values: whole.branches } },
                    states: { data: [], definitions: [{ when: ({ datum, focus }: ChartMarkStateContext<Tile<Row>>) => !isRelated(focus.primary.datum, datum), style: { opacity: theme.dimmedOpacity } }] },
                    render: ({ color }) => {
                        const tiles = boxes.map(({ datum, steps, title, headed: isHeaded, tile: solid, x, y, width, height }, datumIndex) => {
                            const { data, value = 0 } = datum;
                            const point: ChartPoint<Tile<Row>, string, number> & { readonly steps: typeof steps } = {
                                steps,
                                key: `${id}:${data.id}`,
                                markId: id,
                                group: data.branch,
                                groupLabel: data.branch,
                                datum,
                                datumIndex,
                                xValue: title,
                                yValue: data.amount,
                                x: x + width / 2,
                                y: solid ? y + height / 2 : y + strip / 2,
                                color: color(data.branch),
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
                            const fittedName = fitText(data.name, { width: width - 2 * inset, measure: (line) => sized(line, 600) });
                            const legible = fittedName.whole || 2 * fittedName.text.length > data.name.length;
                            const second = solid && lines > 1 ? detail(data, value / (root.value ?? value)) : '';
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
