import { rectCornerRadiiPath } from '@tanstack/charts/renderer/rect';
import type { ChartScene, SceneNode, SceneStyle } from '@tanstack/charts/types';
import { Array, Match, Number, Record } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import type { SceneSeries } from '#/scene/series';
import type { ChartTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const digits = (values: Record.ReadonlyRecord<string, number | undefined>) => Record.map(values, (value) => (value === undefined ? undefined : `${Number.round(value, 2)}`));

const outline = (points: readonly (readonly [number, number])[], end = '') => `M${points.map((point) => point.map((value) => Number.round(value, 2)).join(',')).join('L')}${end}`;

const scoped = (paint: string | undefined, scope: string) => paint?.replace('url(#', `url(#${scope}`);

const ink = (node: SceneNode, scope: string, series: SceneSeries) => {
    const { fill, fillOpacity, stroke, strokeOpacity, strokeWidth, opacity, lineCap, lineJoin, strokeDasharray }: SceneStyle = node.style ?? {};
    return {
        ...digits({ 'fill-opacity': fillOpacity, 'stroke-opacity': strokeOpacity, 'stroke-width': strokeWidth, opacity }),
        fill: scoped(fill, scope),
        stroke: scoped(stroke, scope),
        'stroke-linecap': lineCap,
        'stroke-linejoin': lineJoin,
        'stroke-dasharray': strokeDasharray === '' ? undefined : strokeDasharray,
        'data-series': node.kind === 'group' ? undefined : series.ofNode(node),
    };
};

const drawNode = <M>(h: Html.H<M>, node: SceneNode, scope: string, series: SceneSeries): View.Input<M, never> => {
    const paint = ink(node, scope, series);
    const path = (d: string) => h.path.key(node.key).attrs({ ...paint, d });
    return Match.value(node).pipe(
        Match.discriminatorsExhaustive('kind')({
            group: ({ key, className, translateX = 0, translateY = 0, clip, focus, children }) =>
                focus === undefined &&
                h.g
                    .key(key)
                    .class(className)
                    .attrs({ ...paint, transform: translateX === 0 && translateY === 0 ? undefined : `translate(${translateX} ${translateY})`, 'clip-path': clip === undefined ? undefined : `url(#${scope}${key})` })
                    .children(clip !== undefined && h.clipPath.id(`${scope}${key}`).children(h.rect.attrs(digits({ x: clip.x, y: clip.y, width: clip.width, height: clip.height }))), ...children.map((child) => drawNode(h, child, scope, series))),
            rule: ({ key, x1, y1, x2, y2 }) => h.line.key(key).attrs({ ...paint, ...digits({ x1, y1, x2, y2 }) }),
            polyline: ({ points, path: d }) => path(d ?? outline(points)).attrs({ 'data-path': '', 'vector-effect': 'non-scaling-stroke' }),
            area: ({ points, polygons, path: d }) => path(polygons === undefined ? (d ?? outline(points, 'Z')) : polygons.flatMap((rings) => rings.map((ring) => outline(ring, 'Z'))).join('')).attrs({ 'data-path': '', 'fill-rule': 'evenodd', 'vector-effect': 'non-scaling-stroke' }),
            dot: ({ key, x, y, radius }) => h.circle.key(key).attrs({ ...paint, ...digits({ cx: x, cy: y, r: radius }) }),
            rect: ({ key, x, y, width, height, radius, cornerRadii }) => (cornerRadii === undefined ? h.rect.key(key).attrs({ ...paint, ...digits({ x, y, width, height, rx: radius }) }) : path(rectCornerRadiiPath(x, y, width, height, cornerRadii))),
            label: ({ key, x, y, text, anchor, baseline, rotate, fontSize, fontWeight }) =>
                h.svgText
                    .key(key)
                    .attrs({ ...paint, ...digits({ x, y, 'font-size': fontSize, 'font-weight': fontWeight }), 'text-anchor': anchor, 'dominant-baseline': baseline, transform: rotate === undefined ? undefined : `rotate(${rotate} ${x} ${y})` })
                    .children(text),
        }),
    );
};

const definitions = <M>(h: Html.H<M>, { colors, gradients }: ChartScene, { patterns, background }: ChartTheme, scope: string) =>
    h.defs.children(
        ...Array.zip(colors.domain, patterns).map(([key, pattern], index) => {
            const { width, height, rotation, outline: d, sites, stroke } = pattern.tile();
            const mark = stroke === undefined ? { fill: background } : { fill: 'none', stroke: background, 'stroke-width': `${stroke.width}`, 'stroke-dasharray': stroke.dashes?.join(' ') };
            return h.pattern
                .key(`pattern-${index}`)
                .id(`${scope}pattern-${index}`)
                .attrs({ ...digits({ width, height }), patternUnits: 'userSpaceOnUse', patternTransform: `rotate(${rotation})` })
                .children(h.rect.attrs({ ...digits({ width, height }), fill: colors.map(key) }), ...sites.map(([x, y], site) => h.path.key(`${site}`).attrs({ ...mark, d, transform: `translate(${x} ${y})` })));
        }),
        ...gradients.map(({ id, stops, type, ...ends }) => {
            const gradient = type === 'radial' ? h.radialGradient : h.linearGradient;
            return gradient
                .key(id)
                .id(`${scope}${id}`)
                .attrs(digits(ends))
                .children(...stops.map(({ offset, color, opacity }, index) => h.stop.key(`${index}`).attrs({ ...digits({ offset, 'stop-opacity': opacity }), 'stop-color': color })));
        }),
    );

const layer = <M>(h: Html.H<M>, nodes: readonly SceneNode[], scope: string, series: SceneSeries) => h.g.children(...nodes.map((node) => drawNode(h, node, scope, series)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Drawing = { definitions: <M>(h: Html.H<M>, scene: ChartScene, theme: ChartTheme, scope: string) => h.lazy(definitions, scene, theme, scope), layer: <M>(h: Html.H<M>, nodes: readonly SceneNode[], scope: string, series: SceneSeries) => h.lazy(layer, nodes, scope, series) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drawing };
