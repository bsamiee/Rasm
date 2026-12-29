import { resolveRectCornerRadii } from '@tanstack/charts/renderer/rect';
import type { ChartBounds, ChartScene, SceneGroup, SceneNode, SceneRect, SceneStyle } from '@tanstack/charts/types';
import { pairs } from 'd3-array';
import { Array, Match, Number, Record } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { SceneSeries } from '#/scene/series';
import type { ChartTheme } from '#/theme';

// --- [VALUES] --------------------------------------------------------------------------

const TOUCHING = 0.01;

const SAME = 0.1;

const TILES = 3;

const KEY = { width: 24, height: 12 };

// --- [TYPES] ---------------------------------------------------------------------------

type Span = ReturnType<typeof spanOf>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ATTRIBUTES]

const digits = (values: Record.ReadonlyRecord<string, number | undefined>, places = 2) => Record.map(values, (value) => (value === undefined ? undefined : `${Number.round(value, places)}`));

const formatPath = (points: readonly (readonly [number, number])[], end = '') => `M${points.map((point) => point.map((value) => Number.round(value, 2)).join(',')).join('L')}${end}`;

const scoped = (paint: string | undefined, scope: string) => paint?.replace('url(#', `url(#${scope}`);

const clipOf = (clip: ChartBounds | undefined) => (clip === undefined ? undefined : `xywh(${[clip.x, clip.y, clip.width, clip.height].map((length) => `${Number.round(length, 2)}px`).join(' ')}) view-box`);

const ink = (scope: string, { fill, fillOpacity, stroke, strokeOpacity, strokeWidth, opacity, lineCap, lineJoin, strokeDasharray }: SceneStyle = {}) => ({
    ...digits({ 'fill-opacity': fillOpacity, 'stroke-opacity': strokeOpacity, opacity }, 4),
    ...digits({ 'stroke-width': strokeWidth }),
    fill: scoped(fill, scope),
    stroke: scoped(stroke, scope),
    'stroke-linecap': lineCap,
    'stroke-linejoin': lineJoin,
    'stroke-dasharray': strokeDasharray === '' ? undefined : strokeDasharray,
});

// --- [BARS]

const spanOf = (rect: SceneRect, background: string) => {
    const { x, y, width, height, style: { stroke, strokeWidth = 1 } = {}, radius = 0, cornerRadii: [topLeft, topRight, bottomRight, bottomLeft] = [radius, radius, radius, radius] } = rect;
    const turned = rect.insetAxis === 'y';
    const line = stroke === background ? strokeWidth / 2 : 0;
    const [low, length, from, breadth] = turned ? [x, width, y, height] : [y, height, x, width];
    const inner = (corner: number) => Number.max(0, corner - line);
    const value = rect.interaction?.point?.[turned ? 'x' : 'y'] ?? low;
    return { rect, turned, line, low, high: low + length, from, to: from + breadth, radii: [inner(topLeft), inner(turned ? bottomLeft : topRight), inner(bottomRight), inner(turned ? topRight : bottomLeft)] as const, foot: Math.abs(value - low) > Math.abs(value - low - length) ? low : low + length };
};

const barPath = ({ low, high, from, to }: Pick<Span, 'low' | 'high' | 'from' | 'to'>, whole: Pick<Span, 'low' | 'high' | 'radii'>, turned: boolean): string => {
    const [first, second, third, fourth] = resolveRectCornerRadii(whole.radii, to - from, whole.high - whole.low);
    const point = (...coordinates: readonly [number, number]) => (turned ? coordinates.toReversed() : coordinates).map((value) => Number.round(value, 2)).join(' ');
    const curve = (radius: number, depth: number) => (depth < radius ? radius - Math.sqrt(radius ** 2 - (radius - Number.max(0, depth)) ** 2) : 0);
    const near = (position: number) => point(from + curve(first, position - whole.low) + curve(fourth, whole.high - position), position);
    const far = (position: number) => point(to - curve(second, position - whole.low) - curve(third, whole.high - position), position);
    const clampToBar = Number.clamp({ minimum: low, maximum: high });
    const arc = (radius: number, end: string) => `A${point(radius, radius)} 0 0 ${turned ? 0 : 1} ${end}`;
    return `M${near(low)}L${far(low)}${arc(second, far(clampToBar(whole.low + second)))}L${far(clampToBar(whole.high - third))}${arc(third, far(high))}L${near(high)}${arc(fourth, near(clampToBar(whole.high - fourth)))}L${near(clampToBar(whole.low + first))}${arc(first, near(low))}Z`;
};

const stacksOf = (spans: readonly Span[]): readonly Array.NonEmptyReadonlyArray<Span>[] => {
    const isLong = ({ low, high }: Span) => high > low;
    const sorted = Array.sortWith(spans.filter(isLong), ({ low }) => low, Number.Order);
    const isJoined = pairs(sorted).every(([before, after]) => Math.abs(before.high - after.low) < TOUCHING && before.radii[2] + before.radii[3] + after.radii[0] + after.radii[1] === 0);
    return Array.isReadonlyArrayNonEmpty(sorted) && isJoined ? [sorted, ...spans.filter((span) => !isLong(span)).map(Array.of)] : spans.map(Array.of);
};

const barsOf = (siblings: readonly SceneNode[], background: string) => {
    const spans = siblings.flatMap((node) => (node.kind === 'rect' ? [spanOf(node, background)] : []));
    const columns = Map.groupBy(spans, ({ rect, from }) => (rect.insetAxis === 'x' || rect.insetAxis === 'y' ? from : rect.key));
    const bars = [...columns.values()].flatMap(stacksOf).flatMap((stack) => {
        const inner = ({ line, low, high, from, to }: Span) => {
            const lengthInset = Math.min(line, (high - low) / 4);
            const breadthInset = Math.min(line, (to - from) / 4);
            return { low: low + lengthInset, high: high - lengthInset, from: from + breadthInset, to: to - breadthInset };
        };
        const first = Array.headNonEmpty(stack);
        const last = Array.lastNonEmpty(stack);
        const whole = { low: inner(first).low, high: inner(last).high, radii: [first.radii[0], first.radii[1], last.radii[2], last.radii[3]] as const };
        const base = stack.findLast(({ foot, high }) => foot === high)?.foot ?? first.foot;
        const members = stack.map(({ rect: { key } }) => key);
        return stack.map((span) => {
            const { rect, turned, foot } = span;
            const box = inner(span);
            const middle = (box.low + box.high) / 2;
            const center = (box.from + box.to) / 2;
            const isCell = rect.insetAxis === undefined || rect.insetAxis === 'xy';
            const closed = (position: number) => barPath(isCell ? { low: middle, high: middle, from: center, to: center } : { ...box, low: position, high: position }, { low: position, high: position, radii: [0, 0, 0, 0] }, turned);
            const { low, high, from, to } = box;
            return {
                rect: { ...rect, ...(turned ? { x: low, y: from, width: high - low, height: to - from } : { x: from, y: low, width: to - from, height: high - low }), style: { ...rect.style, ...(span.line > 0 && { stroke: 'none' }) } },
                isPlain: stack.length === 1 && rect.cornerRadii === undefined,
                path: () => barPath(box, whole, turned),
                closed: (others: ReadonlyMap<string, unknown>) => closed(members.some((key) => others.has(key)) ? foot : base),
            };
        });
    });
    return new Map(bars.map((bar) => [bar.rect.key, bar]));
};

// --- [NODES]

const isDrawn = (node: SceneNode) => node.kind !== 'group' || node.focus === undefined;

const drawNode = <M>(h: Html.H<M>, node: SceneNode, shape: string | undefined, scope: string, series: SceneSeries, background: string): View.Content<M, never> => {
    const paint = { ...ink(scope, node.style), 'data-series': node.kind === 'group' ? undefined : series.ofNode(node) };
    const path = (d: string) => h.path.key(node.key).attrs({ ...paint, d });
    const line = (d: string) => path(d).attrs({ 'data-path': '', 'vector-effect': 'non-scaling-stroke' });
    return Match.value(node).pipe(
        Match.discriminatorsExhaustive('kind')({
            group: ({ key, className, translateX = 0, translateY = 0, clip, children }) =>
                h.g
                    .key(key)
                    .class(className)
                    .attrs({ ...paint, transform: translateX === 0 && translateY === 0 ? undefined : `translate(${translateX} ${translateY})`, 'clip-path': clipOf(clip) })
                    .children(...drawNodes(h, children, scope, series, background)),
            rule: ({ key, x1, y1, x2, y2 }) => h.line.key(key).attrs({ ...paint, ...digits({ x1, y1, x2, y2 }) }),
            polyline: ({ points, path: d }) => line(d ?? formatPath(points)),
            area: ({ points, polygons, path: d }) => line(polygons === undefined ? (d ?? formatPath(points, 'Z')) : polygons.flatMap((rings) => rings.map((ring) => formatPath(ring, 'Z'))).join('')).attr('fill-rule', 'evenodd'),
            dot: ({ key, x, y, radius }) => h.circle.key(key).attrs({ ...paint, ...digits({ cx: x, cy: y, r: radius }) }),
            rect: ({ key, x, y, width, height, radius }) => (shape === undefined ? h.rect.key(key).attrs({ ...paint, ...digits({ x, y, width, height, rx: radius }) }) : path(shape)),
            label: ({ key, x, y, text, anchor, baseline, rotate, fontSize, fontWeight }) =>
                h.svgText
                    .key(key)
                    .attrs({ ...paint, ...digits({ x, y, 'font-size': fontSize, 'font-weight': fontWeight }), 'text-anchor': anchor, 'dominant-baseline': baseline, transform: rotate === undefined ? undefined : `rotate(${rotate} ${x} ${y})` })
                    .children(text),
        }),
    );
};

const drawNodes = <M>(h: Html.H<M>, nodes: readonly SceneNode[], scope: string, series: SceneSeries, background: string) => {
    const bars = barsOf(nodes, background);
    return nodes.filter(isDrawn).map((node) => {
        const { rect = node, path, isPlain = true } = bars.get(node.key) ?? {};
        return drawNode(h, rect, isPlain ? undefined : path?.(), scope, series, background);
    });
};

const thinnestOf = (nodes: readonly SceneNode[]) => Number.ReducerMin.combineAll(SceneSeries.leavesOf(nodes).flatMap((leaf) => (leaf.kind === 'rect' ? [{ x: leaf.width, y: leaf.height, xy: Math.min(leaf.width, leaf.height) }[leaf.insetAxis ?? 'xy']] : [])));

const definitions = <M>(h: Html.H<M>, { gradients, nodes }: ChartScene, series: SceneSeries, { patterns, background, fade }: ChartTheme, scope: string) => {
    const thinnest = patterns.length === 0 ? 0 : thinnestOf(nodes);
    const faded = fade === undefined ? [] : series.legend.map(({ color }, slot) => ({ id: `fade-${slot}`, type: 'linear' as const, x1: 0, y1: 0, x2: 0, y2: 1, stops: fade.map((opacity, offset) => ({ offset, color, opacity })) }));
    return h.defs.children(
        ...series.legend.flatMap(({ color }, slot) =>
            Array.fromNullishOr(patterns[slot % patterns.length]).map((pattern) => {
                const { width, height, rotation, path, sites, stroke } = pattern.tile();
                const readable = Number.clamp(thinnest / TILES / Math.max(width, height), { minimum: 1 / (stroke?.width ?? 2), maximum: 1 });
                const mark = stroke === undefined ? { fill: background } : { fill: 'none', stroke: background, 'stroke-width': `${stroke.width}`, 'stroke-dasharray': stroke.dashes?.join(' ') };
                return h.pattern
                    .key(`pattern-${slot}`)
                    .id(`${scope}pattern-${slot}`)
                    .attrs({ ...digits({ width, height }), patternUnits: 'userSpaceOnUse', patternTransform: `rotate(${rotation})${readable === 1 ? '' : ` scale(${Number.round(readable, 3)})`}` })
                    .children(h.rect.attrs({ ...digits({ width, height }), fill: color }), ...sites.map(([x, y], site) => h.path.key(`${site}`).attrs({ ...mark, d: path, transform: `translate(${x} ${y})` })));
            }),
        ),
        ...[...faded, ...gradients].map(({ id, stops, type, ...ends }) => {
            const gradient = type === 'radial' ? h.radialGradient : h.linearGradient;
            return gradient
                .key(id)
                .id(`${scope}${id}`)
                .attrs(digits(ends))
                .children(...stops.map(({ offset, color, opacity }, index) => h.stop.key(`${index}`).attrs({ ...digits({ offset, 'stop-opacity': opacity }), 'stop-color': color })));
        }),
    );
};

// --- [CHANGES]

const groupsOf = (node: SceneNode): readonly SceneGroup[] => (node.kind === 'group' ? [node, ...node.children.flatMap(groupsOf)] : []);

const moving = <M>(h: Html.H<M>, before: SceneNode, after: SceneNode, { width, height }: ChartScene, scope: string, series: SceneSeries, background: string) => {
    const shapesOf = (mark: SceneNode) => new Map(groupsOf(mark).flatMap(({ children }) => [...barsOf(children, background)]));
    const old = shapesOf(before);
    const next = shapesOf(after);
    const groups = groupsOf(after);
    const draw = (rect: SceneRect, was: string, now: string, tint: string | undefined) =>
        h.rect.key(rect.key).attrs({ ...ink(scope, rect.style), ...digits({ width, height }), 'clip-path': `path("${now}")`, 'data-series': series.ofNode(rect), 'data-moving': '', style: `--chart-was:path("${was}");--chart-tint:${scoped(tint, scope) ?? 'none'}` });
    const leaving = [...old].filter(([key]) => !next.has(key)).map(([, bar]) => draw(bar.rect, bar.path(), bar.closed(next), bar.rect.style.fill).attr('data-ending-style', ''));
    const staying = [...next].map(([key, bar]) => draw(bar.rect, old.get(key)?.path() ?? bar.closed(old), bar.path(), (old.get(key) ?? bar).rect.style.fill));
    return h.g
        .class(groups.at(-1)?.className)
        .attr('clip-path', clipOf(groups.find(({ clip }) => clip !== undefined)?.clip))
        .children(...leaving, ...staying);
};

const isMovable = (mark: SceneNode, { gradients }: ChartScene, background: string, most: number) => {
    const units = SceneSeries.unitsOf([mark]);
    return Array.isReadonlyArrayNonEmpty(units) && units.length <= most && units.every(({ kind, style: { fill, stroke = 'none' } = {} }) => kind === 'rect' && (stroke === 'none' || stroke === background) && !gradients.some(({ id }) => fill === `url(#${id})`));
};

const shiftOf = (before: SceneNode, after: SceneNode) => {
    const pointsOf = (mark: SceneNode) => SceneSeries.leavesOf([mark]).flatMap(SceneSeries.ownersOf);
    const old = new Map(pointsOf(before).map((point) => [point.key, point]));
    const moves = pointsOf(after).flatMap(({ key, x, y }) => Array.fromNullishOr(old.get(key)).map((from) => ({ x: x - from.x, y: y - from.y })));
    const [first = { x: 0, y: 0 }] = moves;
    const distance = Math.hypot(first.x, first.y);
    const isShared = moves.length > 1 && distance > TOUCHING && moves.every(({ x, y }) => Math.hypot(x - first.x, y - first.y) <= distance * SAME);
    return isShared ? first : { x: 0, y: 0 };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Drawing = {
    definitions: <M>(h: Html.H<M>, scene: ChartScene, series: SceneSeries, theme: ChartTheme, scope: string) => h.lazy(definitions<M>, scene, series, theme, scope),
    layer: <M>(h: Html.H<M>, nodes: readonly SceneNode[], scope: string, series: SceneSeries, background: string) => h.g.children(...nodes.filter(isDrawn).map((node) => h.lazy(drawNode<M>, node, undefined, scope, series, background))),
    marks: <M>(h: Html.H<M>, { before, after, turn, most }: { readonly before: readonly SceneNode[]; readonly after: readonly SceneNode[]; readonly turn: number; readonly most: number }, scene: ChartScene, scope: string, series: SceneSeries, background: string) => {
        const { width, height, chart, direction } = scene;
        const keyed = (nodes: readonly SceneNode[]) => new Map(nodes.filter(isDrawn).map((node) => [node.key, node]));
        const old = keyed(before);
        const next = keyed(after);
        const version = (node: SceneNode, key: number) => h.g.key(`${key}`).children(h.lazy(drawNode<M>, node, undefined, scope, series, background));
        const drawVersions = (was: SceneNode | undefined, now: SceneNode | undefined, shift: ReturnType<typeof shiftOf>) =>
            was !== undefined && now !== undefined && [was, now].every((mark) => isMovable(mark, scene, background, most))
                ? [h.g.key('moving').children(h.lazy(moving<M>, was, now, scene, scope, series, background))]
                : [was !== undefined && version(was, turn - 1).attr('data-ending-style', ''), now !== undefined && version(now, turn).attrs({ 'data-entering': before.length === 0 ? undefined : '', transform: shift.x === 0 && shift.y === 0 ? undefined : `translate(${-shift.x} ${-shift.y})` })];
        return [...new Set([...next.keys(), ...old.keys()])].map((key) => {
            const was = old.get(key);
            const now = next.get(key);
            const shift = was === undefined || now === undefined ? { x: 0, y: 0 } : shiftOf(was, now);
            const slides = shift.x !== 0 || shift.y !== 0;
            const window = [chart.y / height, 1 - (chart.x + chart.width) / width, 1 - (chart.y + chart.height) / height, chart.x / width].map((share) => `${Number.round(share * 100, 3)}%`).join(' ');
            return h.div
                .key(key)
                .attrs({ 'data-slides': slides ? '' : undefined, style: slides ? `--chart-window:inset(${window});--chart-shift:${Number.round((shift.x / width) * 100, 3)}% ${Number.round((shift.y / height) * 100, 3)}%` : undefined })
                .children(h.svg.attrs({ viewBox: `0 0 ${width} ${height}`, direction }).children(...drawVersions(was, now, shift)));
        });
    },
    swatch: <M>(h: Html.H<M>, units: readonly SceneNode[], color: string, scope: string, background: string) => {
        const middle = { x: KEY.width / 2, y: KEY.height / 2 };
        const box = h.rect.attrs({ width: `${KEY.width}`, height: `${KEY.height}`, rx: '2', fill: color });
        const shapes = units.map((unit) => {
            const paint = ink(scope, unit.kind === 'rect' && unit.style?.stroke === background ? { ...unit.style, stroke: 'none' } : unit.style);
            return Match.value(unit).pipe(
                Match.whenOr({ kind: 'polyline' }, { kind: 'rule' }, () => h.line.attrs({ ...paint, ...digits({ x1: 0, x2: KEY.width, y1: middle.y, y2: middle.y }) })),
                Match.when({ kind: 'dot' }, ({ radius }) => h.circle.attrs({ ...paint, ...digits({ cx: middle.x, cy: middle.y, r: Math.min(radius, middle.y) }) })),
                Match.when({ kind: 'group' }, ({ children }) => h.g.attrs({ transform: `translate(${middle.x} ${middle.y})` }).children(...children.flatMap((leaf) => (leaf.kind === 'area' ? [h.path.attrs({ ...ink(scope, leaf.style), d: leaf.path ?? formatPath(leaf.points, 'Z') })] : [])))),
                Match.orElse(() => box.attrs(paint)),
            );
        });
        return h.svg.attrs({ viewBox: `0 0 ${KEY.width} ${KEY.height}`, 'aria-hidden': 'true' }).children(...(shapes.length === 0 ? [box] : shapes));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drawing };
