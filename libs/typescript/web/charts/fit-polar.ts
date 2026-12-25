import type { ChartBounds, ChartMark, ChartPoint, ChartValue, SceneGroup, SceneLabel, SceneNode } from '@tanstack/charts/types';
import { pointRadial } from 'd3-shape';
import { Array, Iterable, Match, Number, Option, Order } from 'effect';
import { placeLabels } from '#/labels';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';
import { redraw } from '#/scene/redraw';

// --- [VALUES] --------------------------------------------------------------------------

const TURN = 2 * Math.PI;

const LINE = 1;

const ALIKE = 1e-3;

// --- [TYPES] ---------------------------------------------------------------------------

type Place = readonly [x: number, y: number];

type Leaf = Exclude<SceneNode, SceneGroup>;

type Sector = ReturnType<typeof sectorOf>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

const turnOf = (angle: number) => angle - TURN * Math.round(angle / TURN);

const rotated = ([x, y]: Place, turn: number): Place => [x * Math.cos(turn) - y * Math.sin(turn), x * Math.sin(turn) + y * Math.cos(turn)];

const cornersOf = (width: number, height: number, [x, y]: Place = [0, 0]): readonly Place[] => [-1, 1].flatMap((column) => [-1, 1].map((row) => [x + (column * width) / 2, y + (row * height) / 2] as const));

const stepsAcross = (radius: number, sweep: number) => Math.ceil(Math.abs(sweep) / Math.acos(Math.max(0, 1 - LINE / 4 / radius))) + 1;

const spiralOf = ([from, near]: readonly [angle: number, radius: number], [to, far]: readonly [angle: number, radius: number], steps = stepsAcross(Number.max(near, far), to - from)): readonly Place[] =>
    Array.makeBy(steps + 1, (index) => pointRadial(from + ((to - from) * index) / steps, near + ((far - near) * index) / steps));

const extentOf = (places: readonly Place[]) => {
    const xs = places.map(([x]) => x);
    const ys = places.map(([, y]) => y);
    return { left: Number.ReducerMin.combineAll(xs), right: Number.ReducerMax.combineAll(xs), top: Number.ReducerMin.combineAll(ys), bottom: Number.ReducerMax.combineAll(ys) };
};

const sectorOf = (outline: readonly Place[]) => {
    const radii = outline.map(([x, y]) => Math.hypot(x, y));
    const inner = Number.ReducerMin.combineAll(radii);
    const outer = Number.ReducerMax.combineAll(radii);
    const [first = 0, ...rest] = outline.filter((_place, index) => (radii[index] ?? 0) > outer * ALIKE).map(([x, y]) => Math.atan2(x, -y));
    const angles = Array.scan(rest, first, (last, angle) => last + turnOf(angle - last));
    const start = Number.ReducerMin.combineAll(angles);
    const end = Number.ReducerMax.combineAll(angles);
    return { inner, outer, middle: (start + end) / 2, half: (end - start) / 2, center: outer - inner < ALIKE ? outer : (2 * (outer ** 3 - inner ** 3)) / (3 * (outer ** 2 - inner ** 2)) };
};

const holds = ({ inner, outer, middle, half, center }: Sector, { width, height }: Pick<ChartBounds, 'width' | 'height'>, turn: number) => {
    const place = pointRadial(middle, center);
    const [offsetX, offsetY] = rotated(place, -turn);
    const nearest = Math.hypot(Number.max(0, Math.abs(offsetX) - width / 2), Number.max(0, Math.abs(offsetY) - height / 2));
    const inside = ([x, y]: Place) => Math.hypot(x, y) <= outer && (half >= Math.PI || Math.abs(turnOf(Math.atan2(x, -y) - middle)) <= half);
    return (
        nearest >= inner &&
        cornersOf(width, height).every((corner) => {
            const [dx, dy] = rotated(corner, turn);
            return inside([place[0] + dx, place[1] + dy]);
        })
    );
};

const covers = (one: Sector, other: Sector) => other.inner >= one.outer - LINE && Math.abs(turnOf(other.middle - one.middle)) < other.half;

// --- [KEYS]

const ringOf = <Stop extends { readonly series: string; readonly sector: Sector }>(stops: readonly Stop[], { series, sector }: Stop) => {
    const flat = ({ inner, outer }: Sector) => outer - inner < ALIKE;
    return stops.filter((other) => other.series === series && (Math.abs(other.sector.inner - sector.inner) < LINE || (flat(sector) && flat(other.sector))));
};

const walkOf = <Stop extends { readonly key: string; readonly series: string; readonly sector: Sector }>(stops: readonly Stop[]) => {
    const from = (origin: number, { middle }: Sector) => (((middle - origin) % TURN) + TURN) % TURN;
    const gapsOf = (ring: readonly Stop[], origin: number) => {
        const sorted = Array.sortWith(ring, ({ sector }) => from(origin, sector), Number.Order);
        const gaps = Array.zipWith(sorted, [...sorted.slice(1), ...sorted.slice(0, 1)], (one, next) => from(one.sector.middle, next.sector) - one.sector.half - next.sector.half);
        const widest = Number.ReducerMax.combineAll(gaps);
        const closed = ring.length > 1 && gaps.filter((gap) => gap > widest - ALIKE).length > 1;
        return { sorted, closed, first: sorted[(gaps.indexOf(widest) + 1) % sorted.length]?.sector };
    };
    const { closed: whole, first } = gapsOf(
        Array.fromNullishOr(stops[0]).flatMap((stop) => ringOf(stops, stop)),
        0,
    );
    const origin = whole || first === undefined ? 0 : first.middle - first.half;
    const walked = Array.sortWith(stops, ({ sector }) => [Math.round(sector.inner), from(origin, sector)] as const, Order.Tuple([Number.Order, Number.Order]));
    return walked.map((stop) => {
        const { sorted, closed } = gapsOf(ringOf(walked, stop), origin);
        const around = sorted.length > 1 ? sorted : walked;
        const index = around.indexOf(stop);
        const ringNeighbor = (by: 1 | -1) => (closed ? around.at((index + by) % around.length) : around[index + by])?.key;
        const angleTo = ({ sector }: Stop) => Math.abs(turnOf(sector.middle - stop.sector.middle));
        const nearest = Order.mapInput(Order.Tuple([Number.Order, Number.Order]), (other: Stop) => [Number.round(Math.abs(other.sector.center - stop.sector.center), 2), angleTo(other)] as const);
        const radialNeighbor = (by: 1 | -1) =>
            Array.match(
                walked.filter((other) => by * (other.sector.center - stop.sector.center) > LINE && angleTo(other) <= Number.max(stop.sector.half, other.sector.half) + ALIKE),
                { onEmpty: () => undefined, onNonEmpty: (facing) => Array.min(facing, nearest).key },
            );
        return { ...stop, steps: { ArrowLeft: ringNeighbor(-1), ArrowRight: ringNeighbor(1), ArrowUp: radialNeighbor(1), ArrowDown: radialNeighbor(-1) } };
    });
};

// --- [SCENE]

const leavesOf = (nodes: readonly SceneNode[], [dx, dy]: Place = [0, 0]): readonly { readonly node: Leaf; readonly offset: Place }[] =>
    nodes.flatMap((node) => (node.kind === 'group' ? leavesOf(node.focus === undefined ? node.children : [], [dx + (node.translateX ?? 0), dy + (node.translateY ?? 0)]) : [{ node, offset: [dx, dy] as const }]));

const outlineOf = (node: Leaf, side: number, measure: (label: SceneLabel) => ChartBounds): readonly Place[] => {
    const reach = node.kind === 'label' ? 0 : (node.style?.strokeWidth ?? 0);
    const places = Match.value(node).pipe(
        Match.discriminatorsExhaustive('kind')({
            rule: ({ x1, y1, x2, y2 }): readonly Place[] => [
                [x1, y1],
                [x2, y2],
            ],
            polyline: ({ points }) => (points.length === 0 ? cornersOf(side, side) : points),
            area: ({ points }) => points,
            dot: ({ x, y, radius }) => cornersOf(2 * radius, 2 * radius, [x, y]),
            rect: ({ x, y, width, height }) => cornersOf(width, height, [x + width / 2, y + height / 2]),
            label: (label) => {
                const { x, y, width, height } = measure(label);
                return cornersOf(width, height, [x + width / 2 - label.x, y + height / 2 - label.y]).map((corner) => {
                    const [dx, dy] = rotated(corner, ((label.rotate ?? 0) * TURN) / 360);
                    return [label.x + dx, label.y + dy] as const;
                });
            },
        }),
    );
    return reach === 0 ? places : places.flatMap((place) => cornersOf(reach, reach, place));
};

const statesOf = (nodes: readonly SceneNode[]): SceneGroup['states'] => nodes.flatMap((node) => (node.kind === 'group' ? Array.fromNullishOr(node.states ?? statesOf(node.children)) : []))[0];

const renamePoints = (nodes: readonly SceneNode[], pointsByKey: ReadonlyMap<string, ChartPoint>): readonly SceneNode[] => {
    const pointFor = (point: ChartPoint) => pointsByKey.get(point.key) ?? point;
    return nodes.map((node) =>
        Match.value(node).pipe(
            Match.when({ kind: 'group' }, (group) => ({ ...group, children: renamePoints(group.children, pointsByKey), ...(group.states !== undefined && { states: { ...group.states, points: group.states.points.map(pointFor) } }) })),
            Match.when({ interaction: { point: Match.defined } }, (shape) => ({ ...shape, interaction: { point: pointFor(shape.interaction.point) } })),
            Match.orElse((other) => other),
        ),
    );
};

// --- [CIRCLE]

const fitPolar = <D, X extends ChartValue, Y extends ChartValue, SX extends ChartValue, SY extends ChartValue, XId extends string, YId extends string>(
    mark: ChartMark<D, X, Y, SX, SY, XId, YId>,
    { name, value, detail = () => '', place = 'fit', fontSize = 12, fontWeight = 400 }: { readonly name: (datum: D) => string; readonly value: (datum: D) => number; readonly detail?: (datum: D) => string; readonly place?: 'fit' | 'inside' | 'outside' | 'none'; readonly fontSize?: number; readonly fontWeight?: number },
): ChartMark<D, string, number, SX, SY, XId, YId> =>
    redraw(mark, ({ id, surface, render }) => {
        const { chart, layout, theme } = surface;
        const rightToLeft = layout.typography?.direction === 'rtl';
        const sized = (text: string) => measureLabel(layout, { x: 0, y: 0, text, fontSize, fontWeight, anchor: 'middle', baseline: 'middle' });
        const labelled = (datum: D, width: number) => {
            const whole = `${name(datum)} ${detail(datum)}`.trim();
            const measure = (line: string) => sized(line).width;
            return measure(whole) <= width ? whole : fitText(name(datum), { width, measure }).text;
        };
        const drawAt = (side: number, [x, y]: Place) => render({ ...surface, chart: { x: x - side / 2, y: y - side / 2, width: side, height: side } });
        const outlined = (side: number) => {
            const { nodes, points = [] } = drawAt(side, [0, 0]);
            const pointsByKey = new Map(points.map((point) => [point.key, point]));
            const leaves = leavesOf(nodes).map(({ node, offset: [dx, dy] }) => ({ node, arc: node.kind === 'area' ? node.points.map(([x, y]) => [x + dx, y + dy] as const) : [], outline: outlineOf(node, side, (own) => measureLabel(layout, own)).map(([x, y]) => [x + dx, y + dy] as const) }));
            const slices = leaves.flatMap(({ node, arc, outline }) => (node.kind === 'area' ? Array.fromNullishOr(pointsByKey.get(node.interaction?.point?.key ?? '')).map((point) => ({ point, sector: sectorOf(outline), arc: sectorOf(arc) })) : []));
            return { leaves, slices };
        };

        const smallest = Number.min(chart.width, chart.height);
        const bare = extentOf(outlined(smallest).leaves.flatMap(({ node, outline }) => (node.kind === 'label' ? [] : outline)));
        const largest = smallest * Number.min(chart.width / (bare.right - bare.left), chart.height / (bare.bottom - bare.top));
        const room = Number.max(chart.width / 4, (chart.width - largest) / 2) - 2 * fontSize;

        const arrange = (side: number) => {
            const { leaves, slices } = outlined(side);
            const shape = extentOf(leaves.flatMap(({ outline }) => outline));
            const above = (chart.height - (shape.bottom - shape.top)) / 2 - shape.top;
            const reach = Number.ReducerMax.combineAll([0, ...slices.map(({ sector }) => sector.outer)]);
            const sliceLabels = slices
                .filter(({ arc: { half, outer } }) => half * outer > ALIKE)
                .map(({ point, sector }) => {
                    const covered = slices.some((other) => covers(sector, other.sector));
                    const chord = 2 * Math.sqrt(Number.max(0, sector.outer ** 2 - (sector.center + fontSize) ** 2));
                    const texts = [labelled(point.datum, Number.Number.POSITIVE_INFINITY), ...(covered ? [labelled(point.datum, chord - fontSize)] : [])];
                    const turned = [0, sector.middle - TURN / 4, sector.middle].map((turn) => (Math.cos(turn) < 0 ? turn + TURN / 2 : turn));
                    const turns = { fit: covered ? turned : [0], inside: turned, outside: [], none: [] }[place];
                    const insideLabel = Array.findFirst(
                        texts.flatMap((text) => turns.map((turn) => ({ text, turn, ...sized(text) }))),
                        ({ text, turn, width, height }) => text !== '' && holds(sector, { width: width + fontSize / 2, height: height + fontSize / 2 }, turn),
                    );
                    return { point, sector, covered, insideLabel };
                });
            const open = sliceLabels.flatMap(({ point, sector, covered, insideLabel }) => {
                const fitted = labelled(point.datum, room);
                const angle = turnOf(sector.middle);
                return Option.isSome(insideLabel) || covered || place === 'inside' || place === 'none' || fitted === ''
                    ? []
                    : [{ point, text: fitted, wide: sized(fitted).width, hand: angle < 0 ? -1 : 1, angle: Math.abs(angle), outer: sector.outer, position: -(reach + fontSize) * Math.cos(angle), size: Number.max(fontSize, sized(fitted).height), weight: sector.half * sector.outer }];
            });
            const beside = [-1, 1].flatMap((hand) => {
                const names = open.filter((own) => own.hand === hand);
                const base = reach + fontSize / 2;
                const nearest = base + Number.max(fontSize, Number.ReducerMax.combineAll([0, ...names.map(({ size }) => size / 2)]));
                const placedLabels = placeLabels(names, { start: Number.max(-above, -nearest), end: Number.min(chart.height - above, nearest), gap: fontSize / 4 });
                const faceLabels = (clear: number) => placedLabels.map((own) => ({ ...own, offsetX: Math.sqrt(clear ** 2 - own.position ** 2), facing: Math.acos(-own.position / clear) }));
                const around = faceLabels(nearest);
                const stacked = Number.ReducerMax.combineAll([0, ...around.map(({ angle, facing }) => around.filter((other) => (other.angle - angle) * (other.angle - facing) <= 0).length)]);
                const clear = Number.max(nearest, base + 3 * LINE * stacked);
                const steps = Number.ReducerMax.combineAll([1, ...around.map(({ angle, facing }) => stepsAcross(clear, facing - angle))]);
                return faceLabels(clear).map((own) => ({ ...own, edge: hand * (own.offsetX + fontSize / 4), leader: [pointRadial(own.angle, own.outer), ...spiralOf([own.angle, base], [own.facing, clear], steps)].map(([x, y]) => [hand * x, y] as const) }));
            });
            const lined = extentOf([...beside.flatMap(({ leader }) => leader), [shape.left, shape.top], [shape.right, shape.bottom]]);
            const left = Number.ReducerMin.combineAll([lined.left, ...beside.map(({ edge, wide }) => edge - wide)]);
            const right = Number.ReducerMax.combineAll([lined.right, ...beside.map(({ edge, wide }) => edge + wide)]);
            const margin = Number.max(shape.top - lined.top, lined.bottom - shape.bottom);
            return { slices, sliceLabels, beside, center: [chart.x + (chart.width - left - right) / 2, chart.y + above] as const, share: Number.min(chart.width / (right - left), chart.height / (shape.bottom - shape.top + 2 * margin)) };
        };

        const tried = Iterable.unfold(
            Option.liftPredicate(largest, (side) => side > 0),
            Option.map((side) => {
                const arranged = arrange(side);
                const next = side * Number.min(1, arranged.share);
                return [{ side, ...arranged }, Option.liftPredicate(next, Number.isLessThan(side - LINE / 2))] as const;
            }),
        );
        return Option.match(Array.last([...tried]), {
            onNone: () => ({ nodes: [], points: [] }),
            onSome: ({ side, slices, sliceLabels, beside, center }) => {
                const scene = drawAt(side, center);
                const toChart = ([x, y]: Place): Place => [center[0] + x, center[1] + y];
                const sectors = new Map(slices.map(({ point, arc }) => [point.key, arc]));
                const places = walkOf((scene.points ?? []).map((point) => ({ point, key: point.key, series: `${point.markId} ${point.group}`, sector: sectors.get(point.key) ?? sectorOf([[point.x - center[0], point.y - center[1]]]) })));
                const points = new Map(places.map(({ point, steps }) => [point.key, { ...point, ...(point.group === null && { groupLabel: name(point.datum) }), xValue: name(point.datum), yValue: value(point.datum), steps }] as const));
                const labelOf = (point: ChartPoint, [x, y]: Place, text: string, style: SceneLabel['style'], shape: Pick<SceneLabel, 'anchor' | 'rotate'>): SceneLabel => ({
                    kind: 'label',
                    key: `${point.key}:name`,
                    x,
                    y,
                    text,
                    baseline: 'middle',
                    fontSize,
                    fontWeight,
                    pointOwner: points.get(point.key) ?? point,
                    ...(style !== undefined && { style }),
                    ...shape,
                });
                const inside = sliceLabels.flatMap(({ point, sector, insideLabel }) =>
                    Option.toArray(insideLabel).map(({ text, turn }) => labelOf(point, toChart(pointRadial(sector.middle, sector.center)), text, { fill: `contrast-color(${point.color})`, stroke: 'none' }, { anchor: 'middle', ...(turn !== 0 && { rotate: (turn * 360) / TURN }) })),
                );
                const outside = beside.flatMap(({ point, text, edge, position, hand, leader }): readonly SceneNode[] => [
                    { kind: 'polyline', key: `${point.key}:leader`, points: leader.map(toChart), pointOwner: points.get(point.key) ?? point, style: { fill: 'none', stroke: point.color, strokeWidth: LINE, strokeDasharray: '' } },
                    labelOf(point, toChart([edge, position]), text, { fill: theme.foreground }, { anchor: hand > 0 === rightToLeft ? 'end' : 'start' }),
                ]);
                const states = statesOf(scene.nodes);
                return {
                    ...scene,
                    points: [...points.values()],
                    nodes: [
                        ...renamePoints(scene.nodes, points),
                        {
                            kind: 'group',
                            key: `${id}:names`,
                            className: 'ts-chart__text',
                            ariaHidden: true,
                            children: [...inside, ...outside],
                            ...(states !== undefined && { states: { ...states, points: [...points.values()], definitions: states.definitions.map(({ when, style: { opacity } }) => ({ when, style: { ...(opacity !== undefined && { opacity }) } })) } }),
                        },
                    ],
                };
            },
        });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { fitPolar };
