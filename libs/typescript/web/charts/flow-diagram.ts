import { createMarkWithScaleValues } from '@tanstack/charts/mark/scale-values';
import type { ChartMark, ChartMarkStateContext, ChartPoint, SceneNode } from '@tanstack/charts/types';
import { path } from 'd3-path';
import { type SankeyLink, type SankeyNode, sankey, sankeyJustify } from 'd3-sankey';
import { area, curveBumpX } from 'd3-shape';
import { Array, Function, Graph, Iterable, Number, Option, Order, Record } from 'effect';
import { placeLabels } from '#/labels';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';
import type { ChartTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type FlowPart<Row> = { readonly kind: 'node'; readonly key: string; readonly value: number } | { readonly kind: 'link'; readonly key: string; readonly source: string; readonly target: string; readonly value: number; readonly row: Row };

type Place = readonly [x: number, y: number];

interface Stop {
    readonly key: string;
    readonly fixedValue: number;
}

interface Band<Row> {
    readonly part: Extract<FlowPart<Row>, { readonly kind: 'link' }>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NETWORK]

const withoutCycles = <N, E extends { readonly value: number }>(whole: Graph.DirectedGraph<N, E>) => {
    const weight = (graph: typeof whole, edge: number) => Option.match(Graph.getEdge(graph, edge), { onNone: () => 0, onSome: ({ data }) => data.value });
    const opened = Iterable.unfold(Option.some(whole), (current) =>
        Option.map(current, (graph) => {
            const next = Option.map(Graph.findCycle(graph), ({ edges }) => {
                const [smallest = 0] = Array.sortWith(edges, (edge) => [weight(graph, edge), -edge] as const, Order.Tuple([Number.Order, Number.Order]));
                return Graph.mutate(graph, (mutable) => {
                    Graph.removeEdge(mutable, smallest);
                });
            });
            return [graph, next] as const;
        }),
    );
    return Array.lastNonEmpty(Array.prepend([...opened].slice(1), whole));
};

const relatedTo = <Row>(network: Graph.DirectedGraph<string, Band<Row>['part']>, indexes: ReadonlyMap<string, number>) =>
    Function.memoize((part: FlowPart<Row>): ((other: FlowPart<Row>) => boolean) => {
        const [from, to] = part.kind === 'node' ? [part.key, part.key] : [part.source, part.target];
        const walk = (key: string, direction: 'incoming' | 'outgoing') => new Set(Graph.values(Graph.dfs(network, { start: Array.fromNullishOr(indexes.get(key)), direction })));
        const above = walk(from, 'incoming');
        const below = walk(to, 'outgoing');
        return (other) => other.key === part.key || (other.kind === 'node' ? above.has(other.key) || below.has(other.key) : [above, below].some((side) => side.has(other.source) && side.has(other.target)));
    });

// --- [GEOMETRY]

const middleOf = (places: readonly Place[]) => {
    const [x1, y1] = places[0] ?? [0, 0];
    const [x2, y2] = places.at(-1) ?? [0, 0];
    return { x: (x1 + x2) / 2, y: (y1 + y2) / 2 };
};

const bandOf = (stops: readonly Place[], width: number) => {
    const between = ([x1, y1]: Place, [x2, y2]: Place): readonly Place[] => {
        const steps = Math.ceil(Math.abs(y2 - y1) / 2) + 1;
        const cubicBezier = (from: number, near: number, far: number, to: number, share: number) => (1 - share) ** 3 * from + 3 * (1 - share) ** 2 * share * near + 3 * (1 - share) * share ** 2 * far + share ** 3 * to;
        return Array.makeBy(steps, (index) => (index + 1) / steps).map((share) => [cubicBezier(x1, (x1 + x2) / 2, (x1 + x2) / 2, x2, share), cubicBezier(y1, y1, y2, y2, share)] as const);
    };
    const middle = [...stops.slice(0, 1), ...Array.zip(stops, stops.slice(1)).flatMap(([from, to]) => between(from, to))];
    const outline = area<Place>()
        .x(([x]) => x)
        .y0(([, y]) => y + width / 2)
        .y1(([, y]) => y - width / 2)
        .curve(curveBumpX);
    return { path: outline([...stops]) ?? '', points: [...middle.map(([x, y]) => [x, y - width / 2] as const), ...middle.toReversed().map(([x, y]) => [x, y + width / 2] as const)] };
};

const loopOf = ([x1, y1]: Place, [x2, y2]: Place, bottom: number, [after, before]: readonly [number, number], forward: number) => {
    const corners = [
        [x1 + forward * after, y1],
        [x1 + forward * after, bottom],
        [x2 - forward * before, bottom],
        [x2 - forward * before, y2],
    ] as const;
    const pen = path();
    pen.moveTo(x1, y1);
    Array.zip(corners, [...corners.slice(1), [x2, y2] as const]).forEach(([[x, y], [nextX, nextY]], index) => {
        pen.arcTo(x, y, nextX, nextY, Number.min(index < 2 ? after : before, (bottom - (index < 2 ? y1 : y2)) / 2));
    });
    pen.lineTo(x2, y2);
    return { path: pen.toString(), points: [[x1, y1] as const, ...corners, [x2, y2] as const] };
};

// --- [DIAGRAM]

const flowDiagram = <Row extends object>(
    rows: readonly Row[],
    {
        theme,
        source,
        target,
        value,
        name = Function.identity,
        align = sankeyJustify,
        nodeSort,
        linkSort,
        iterations = 6,
        fontSize = 12,
        nodeWidth = fontSize,
        nodePadding = fontSize * 1.5,
        fillOpacity = 0.4,
    }: {
        readonly theme: ChartTheme;
        readonly source: (row: Row) => string;
        readonly target: (row: Row) => string;
        readonly value: (row: Row) => number;
        readonly name?: (key: string) => string;
        readonly align?: (node: SankeyNode<Stop, Band<Row>>, columns: number) => number;
        readonly nodeSort?: ((one: SankeyNode<Stop, Band<Row>>, other: SankeyNode<Stop, Band<Row>>) => number) | null;
        readonly linkSort?: ((one: SankeyLink<Stop, Band<Row>>, other: SankeyLink<Stop, Band<Row>>) => number) | null;
        readonly iterations?: number;
        readonly fontSize?: number;
        readonly nodeWidth?: number;
        readonly nodePadding?: number;
        readonly fillOpacity?: number;
    },
): ChartMark<FlowPart<Row>, string, number, never, never> => {
    const parts = rows.map((row, index) => ({ kind: 'link' as const, key: `link:${index}`, source: source(row), target: target(row), value: value(row), row })).filter((part) => part.value > 0);
    const keys = Array.dedupe(parts.flatMap((part) => [part.source, part.target]));
    const indexes = new Map(keys.map((key, index) => [key, index]));
    const whole = Graph.directed<string, (typeof parts)[number]>((mutable) => {
        keys.forEach((key) => {
            Graph.addNode(mutable, key);
        });
        parts.forEach((part) => {
            Graph.addEdge(mutable, indexes.get(part.source) ?? 0, indexes.get(part.target) ?? 0, part);
        });
    });
    const network = withoutCycles(whole);
    const forward = new Set([...Graph.values(Graph.edges(network))].map(({ data }) => data));
    const returned = parts.filter((part) => !forward.has(part));
    const totalsOf = (side: 'source' | 'target') =>
        Record.map(
            Array.groupBy(parts, (part) => part[side]),
            (own) => Number.sumAll(own.map((part) => part.value)),
        );
    const sent = totalsOf('source');
    const arrived = totalsOf('target');
    const nodes = keys.map((key) => ({ kind: 'node' as const, key, value: Number.max(sent[key] ?? 0, arrived[key] ?? 0) }));
    const related = relatedTo(network, indexes);

    return createMarkWithScaleValues<FlowPart<Row>, string, number, never, never>(({ markIndex }) => {
        const id = `flow-${markIndex}`;
        return {
            id,
            channels: {},
            seriesFromColor: true,
            resolveLayout: ({ chart, layout }) => {
                const mirrored = layout.typography?.direction === 'rtl';
                const mirrorX = (x: number) => (mirrored ? 2 * chart.x + chart.width - x : x);
                const arranged = (stops: readonly Stop[], links: readonly (Band<Row> & { readonly source: string; readonly target: string })[], aligned: typeof align, extent: { readonly left: number; readonly right: number; readonly bottom: number }, padding: number) =>
                    stops.length === 0
                        ? { nodes: [], links: [] }
                        : sankey<Stop, Band<Row>>()
                              .nodeId(({ key }) => key)
                              .nodeAlign(aligned)
                              .nodeSort(nodeSort)
                              .linkSort(linkSort)
                              .nodeWidth(nodeWidth)
                              .nodePadding(padding)
                              .iterations(iterations)
                              .extent([
                                  [chart.x + extent.left, chart.y],
                                  [chart.x + chart.width - extent.right, chart.y + chart.height - extent.bottom],
                              ])({ nodes: stops.map((stop) => ({ ...stop })), links: links.map((link) => ({ ...link, value: link.part.value })) });
                const own = nodes.map(({ key, value: total }) => ({ key, fixedValue: total }));
                const onward = [...forward];
                const first = arranged(
                    own,
                    onward.map((part) => ({ part, source: part.source, target: part.target })),
                    align,
                    { left: 0, right: 0, bottom: 0 },
                    0,
                ).nodes;
                const last = Number.ReducerMax.combineAll([0, ...first.map(({ depth = 0 }) => depth)]);
                const layers = new Map(first.map((node) => [node.key, Number.clamp(Math.floor(align(node, last + 1)), { minimum: 0, maximum: last })]));
                const routes = onward.map((part) => {
                    const from = layers.get(part.source) ?? 0;
                    const to = layers.get(part.target) ?? 0;
                    const skipped = Array.makeBy(Number.max(1, to - from - 1), (hop) => ({ key: `${part.key}@${from + hop + 1}`, layer: from + hop + 1 })).filter(({ layer }) => layer < to);
                    return { part, skipped, keys: [part.source, ...skipped.map(({ key }) => key), part.target] };
                });
                const passing = routes.flatMap(({ part, skipped }) => skipped.map(({ key, layer }) => ({ key, layer, fixedValue: part.value })));
                const passed = new Map(passing.map(({ key, layer }) => [key, layer]));
                const layerOf = (key: string) => layers.get(key) ?? passed.get(key) ?? 0;
                const columns = [...Map.groupBy([...own, ...passing], ({ key }) => layerOf(key)).values()];
                const longest = Number.ReducerMax.combineAll([2, ...columns.map(({ length }) => length)]);
                const padding = Number.min(nodePadding, chart.height / 2 / (longest - 1 + returned.length));
                const turned = Number.sumAll(returned.map((part) => part.value));
                const scale = Number.ReducerMin.combineAll(columns.map((column) => (chart.height - padding * (column.length - 1 + returned.length)) / (Number.sumAll(column.map(({ fixedValue }) => fixedValue)) + turned)));
                const [reach, loops] = Array.mapAccum(
                    Array.sortWith(returned, (part) => [layerOf(part.source) - layerOf(part.target), part.value] as const, Order.Tuple([Number.Order, Number.Order])),
                    0,
                    (used, part: Band<Row>['part']) => {
                        const width = part.value * scale;
                        return [used + padding + width, { part, width, out: used + padding + width / 2 }] as const;
                    },
                );
                const reaches = (side: 'source' | 'target') =>
                    Array.mapAccum(loops, Record.empty<string, number>(), (used, { part, width }) => {
                        const column = String(layerOf(part[side]));
                        const inner = used[column] ?? 0;
                        return [{ ...used, [column]: inner + padding + width }, inner + padding + width / 2] as const;
                    });
                const [rightward, after] = reaches('source');
                const [leftward, before] = reaches('target');
                const share = (chart.width - nodeWidth) / (last + 2);
                const left = Number.min(leftward['0'] ?? 0, share);
                const right = Number.min(rightward[String(last)] ?? 0, share);
                const pitch = (chart.width - left - right - nodeWidth) / (last || 1);
                const flow = arranged(
                    [...own, ...passing.map(({ key, fixedValue }) => ({ key, fixedValue }))],
                    routes.flatMap(({ part, keys: through }) => Array.zipWith(through, through.slice(1), (from, to) => ({ part, source: from, target: to }))),
                    ({ key }) => layerOf(key),
                    { left, right, bottom: reach },
                    padding,
                );
                const boxes = new Map(
                    flow.nodes.map(({ key, y0 = 0, y1 = 0 }) => {
                        const layer = layerOf(key);
                        const x0 = chart.x + left + layer * pitch;
                        return [key, { layer, x0, x1: x0 + nodeWidth, y0, y1 }] as const;
                    }),
                );
                const stops = own.flatMap(({ key, fixedValue }) => Array.fromNullishOr(boxes.get(key)).map((box) => ({ key, fixedValue, ...box })));
                const floor = chart.y + chart.height - reach;
                const largest = (side: 'source' | 'target', key: string) =>
                    Array.match(
                        parts.filter((part) => part[side] === key),
                        {
                            onEmpty: () => undefined,
                            onNonEmpty: (linked) =>
                                Array.max(
                                    linked,
                                    Order.mapInput(Number.Order, (part: Band<Row>['part']) => part.value),
                                ).key,
                        },
                    );
                const stacked = (all: readonly { readonly key: string; readonly y: number }[], key: string) => {
                    const sorted = Array.sortWith(all, ({ y }) => y, Number.Order);
                    const index = sorted.findIndex((entry) => entry.key === key);
                    return { ArrowUp: sorted[index - 1]?.key, ArrowDown: sorted[index + 1]?.key };
                };
                const horizontalSteps = (back: string | undefined, on: string | undefined) => (mirrored ? { ArrowLeft: on, ArrowRight: back } : { ArrowLeft: back, ArrowRight: on });
                const heights = stops.map(({ key, layer, y0, y1 }) => ({ key, layer, y: (y0 + y1) / 2 }));
                const stepsOf = (part: FlowPart<Row>): Record.ReadonlyRecord<string, string | undefined> =>
                    part.kind === 'node'
                        ? {
                              ...horizontalSteps(largest('target', part.key), largest('source', part.key)),
                              ...stacked(
                                  heights.filter(({ layer }) => layer === boxes.get(part.key)?.layer),
                                  part.key,
                              ),
                          }
                        : {
                              ...horizontalSteps(part.source, part.target),
                              ...stacked(
                                  bands.filter((band) => band.part.source === part.source).map((band) => ({ key: band.part.key, y: band.y })),
                                  part.key,
                              ),
                          };
                const forwards = mirrored ? -1 : 1;

                const attached = (side: 'source' | 'target'): readonly Place[] =>
                    Array.mapAccum(loops, Record.empty<string, number>(), (used, { part, width }) => {
                        const key = part[side];
                        const { x0 = 0, x1 = 0, y1 = 0 } = boxes.get(key) ?? {};
                        const inner = used[key] ?? 0;
                        return [{ ...used, [key]: inner + width }, [mirrorX(side === 'source' ? x1 : x0), y1 - inner - width / 2] as const] as const;
                    })[1];

                const origins = attached('source');
                const destinations = attached('target');
                const bands = [
                    ...Object.values(Array.groupBy(flow.links, ({ part }) => part.key)).map((hops) => {
                        const [{ part, width = 0 }] = hops;
                        const legs = Array.sortWith(
                            hops.map(({ target: end, y0 = 0, y1 = 0 }) => ({ layer: typeof end === 'object' ? layerOf(end.key) : 0, y0, y1 })),
                            ({ layer }) => layer,
                            Number.Order,
                        );
                        const stations = legs.flatMap(({ layer, y0, y1 }): readonly Place[] => [
                            [mirrorX(chart.x + left + (layer - 1) * pitch + nodeWidth), y0],
                            [mirrorX(chart.x + left + layer * pitch), y1],
                        ]);
                        return { part, ...middleOf(stations), draw: (paint: string) => ({ kind: 'area' as const, ...bandOf(stations, width), style: { fill: paint, fillOpacity } }) };
                    }),
                    ...loops.map(({ part, width, out }, index) => {
                        const from = origins[index] ?? [0, 0];
                        const to = destinations[index] ?? [0, 0];
                        const loop = loopOf(from, to, floor + out, [Number.min(after[index] ?? 0, mirrorX(chart.x + chart.width) * forwards - from[0] * forwards - width / 2), Number.min(before[index] ?? 0, to[0] * forwards - mirrorX(chart.x) * forwards - width / 2)], forwards);
                        return { part, x: middleOf([from, to]).x, y: floor + out, draw: (paint: string) => ({ kind: 'polyline' as const, ...loop, style: { fill: 'none', stroke: paint, strokeOpacity: fillOpacity, strokeWidth: width, lineCap: 'butt' as const } }) };
                    }),
                ];

                const names = Object.values(Array.groupBy(stops, ({ layer }) => String(layer))).flatMap((column) => {
                    const [{ layer, x0, x1 }] = column;
                    const next = [...boxes.values()].find((box) => box.layer === (layer === last ? layer - 1 : layer + 1));
                    const gap = layer === last ? x0 - (next?.x1 ?? chart.x) : (next?.x0 ?? chart.x + chart.width) - x1;
                    const width = gap / (layer >= last - 1 && last > 0 ? 2 : 1) - fontSize;
                    const leading = layer === last && last > 0;
                    const x = mirrorX(leading ? x0 - fontSize / 2 : x1 + fontSize / 2);
                    const columnLabels = column.map(({ key, y0, y1, fixedValue }) => ({ key, text: fitText(name(key), { width, measure: (text) => measureLabel(layout, { x: 0, y: 0, text, fontSize }).width }).text, position: (y0 + y1) / 2, size: fontSize, weight: fixedValue })).filter(({ text }) => text !== '');
                    return placeLabels(columnLabels, { start: chart.y, end: chart.y + chart.height, gap: fontSize / 4 }).map(({ key, text, position }) => ({
                        key,
                        label: { kind: 'label' as const, x, y: position, text, anchor: leading ? ('end' as const) : ('start' as const), baseline: 'middle' as const, fontSize, style: { fill: theme.foreground, stroke: theme.background, strokeWidth: fontSize / 4, lineJoin: 'round' as const } },
                    }));
                });

                return {
                    channels: { color: { scale: 'color', values: keys } },
                    states: { data: [], definitions: [{ when: ({ datum, focus }: ChartMarkStateContext<FlowPart<Row>>) => !related(focus.primary.datum)(datum), style: { opacity: theme.dimmedOpacity } }] },
                    render: ({ color }) => {
                        const pointOf = (part: FlowPart<Row>, group: string, title: string, x: number, y: number, datumIndex: number): ChartPoint<FlowPart<Row>, string, number> & { readonly steps: Record.ReadonlyRecord<string, string | undefined> } => ({
                            steps: Record.map(stepsOf(part), (key) => (key === undefined ? undefined : `${id}:${key}`)),
                            key: `${id}:${part.key}`,
                            markId: id,
                            group,
                            groupLabel: group,
                            datum: part,
                            datumIndex,
                            xValue: title,
                            yValue: part.value,
                            x,
                            y,
                            color: color(group),
                        });
                        const links = bands.map(({ part, x, y, draw }, index) => {
                            const point = pointOf(part, part.source, [part.source, part.target].map(name).join(mirrored ? ' ← ' : ' → '), x, y, index);
                            return { point, node: { ...draw(point.color), key: point.key, interaction: { point } } };
                        });
                        const bars = nodes.map((part, index) => {
                            const { x0 = 0, x1 = 0, y0 = 0, y1 = 0 } = boxes.get(part.key) ?? {};
                            const point = pointOf(part, part.key, name(part.key), mirrorX((x0 + x1) / 2), (y0 + y1) / 2, bands.length + index);
                            return { point, node: { kind: 'rect' as const, key: point.key, x: Math.min(mirrorX(x0), mirrorX(x1)), y: y0, width: x1 - x0, height: y1 - y0, interaction: { point }, style: { fill: point.color } } };
                        });
                        const owners = new Map(bars.map(({ point }) => [point.datum.key, point]));
                        const labels = names.map(({ key, label }): SceneNode => ({ ...label, key: `${id}:${key}:name`, ...Record.getSomes({ pointOwner: Option.fromUndefinedOr(owners.get(key)) }) }));
                        return { points: [...links, ...bars].map(({ point }) => point), nodes: [{ kind: 'group', key: id, className: 'ts-chart__link ts-chart__rect ts-chart__text', ariaHidden: true, children: [...[...links, ...bars].map(({ node }) => node), ...labels] }] };
                    },
                };
            },
        };
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { flowDiagram };
