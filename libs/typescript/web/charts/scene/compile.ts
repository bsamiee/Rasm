import type { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { isResponsiveChartDefinition } from '@tanstack/charts/runtime';
import { createChartScene, defaultChartTheme } from '@tanstack/charts/scene';
import type { ChartBounds, ChartDefinition, ChartPoint, ChartScene, ChartTextMeasurer, ChartValue, InitializedMark, MarkRenderContext, MarkResolvedLayoutContext, ResolvedScale, SceneFocusGuideAxis, SceneGroup, SceneLabel, SceneNode, StaticChartDefinition } from '@tanstack/charts/types';
import { pairs } from 'd3-array';
import { Array, Function, Graph, Match, Number, Option, Order, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { ChartInspection } from '#/inspection';
import type { ChartProvider } from '#/provider';
import { fitText } from '#/scene/fit-text';
import { measureLabel } from '#/scene/measure-label';
import { presentScale } from '#/scene/present-scale';
import { remember } from '#/scene/remember';
import { SceneSeries } from '#/scene/series';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = ['x', 'y'] as const;

const LENGTH = { x: 'width', y: 'height' } as const;

const EDGE = 0.5;

const SAME_PLACE = 10_000;

const BAR_SHARE = 0.8;

const DASHES = ['', '8 5', '1 5', '10 5 1 5'];

const SETTINGS: ReadonlySet<string> = new Set<keyof Intl.DateTimeFormatOptions>(['calendar', 'hour12', 'hourCycle', 'numberingSystem', 'timeZone']);

const FONT = { family: 'sans-serif', size: 12, weight: '400', style: 'normal', spacing: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

type Changes = Partial<Parameters<typeof presentScale>[1]>;

type Style = Partial<Parameters<ChartTextMeasurer>[1]> & { readonly fontSize: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RANGE]

const isCallable = (value: unknown): value is () => unknown => Predicate.isFunction(value);

const baseOf = (scale: unknown) => {
    const instance = isCallable(scale) && !('copy' in scale) ? scale() : scale;
    return Predicate.hasProperty(instance, 'base') && isCallable(instance.base) ? [globalThis.Number(instance.base())] : [];
};

const nearestZero = (values: readonly unknown[]) => Array.sortWith(values.map(globalThis.Number), Math.abs, Number.Order).find((value) => value !== 0) ?? 1;

const powerBelow = (values: readonly unknown[], base: number) => {
    const least = nearestZero(values);
    return Math.sign(least) * base ** (Math.ceil(Number.round(Math.log(Math.abs(least)) / Math.log(base), 9)) - 1);
};

const widthOf = (positions: readonly number[]) => {
    const sorted = Array.sort(new Set(positions), Number.Order);
    const distances = pairs(sorted, (before, after) => after - before);
    const smallest = Number.ReducerMax.combineAll(distances) / SAME_PLACE;
    const separations = distances.filter((distance) => distance > smallest);
    return separations.length === distances.length ? 0 : Number.ReducerMin.combineAll(separations) * BAR_SHARE;
};

const viewOf = (channels: InitializedMark['channels'], { chart, surface, scales }: MarkRenderContext, clip = false): ChartBounds | undefined => {
    const extentOn = (axis: 'x' | 'y') => {
        const { scale: id = '', values = [] } = channels[axis] ?? {};
        const { [id]: scale } = scales;
        const start = chart[axis] - (scale?.viewport?.translate ?? 0);
        const end = start + chart[LENGTH[axis]];
        const cuts = scale !== undefined && (clip || values.map(scale.map).some((position) => Math.abs(position - Number.clamp(position, { minimum: start, maximum: end })) > EDGE));
        return cuts ? { cuts, start, length: end - start } : { cuts, start: surface[axis], length: surface[LENGTH[axis]] };
    };
    const x = extentOn('x');
    const y = extentOn('y');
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
        const renderInView = (draw: typeof render) => (surface: MarkRenderContext) => {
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
            return { ...resolved, render: renderInView(draw) };
        };
        return { ...initialized, channels, render: renderInView(render), ...(resolveLayout !== undefined && { resolveLayout: layout(resolveLayout) }) };
    },
});

// --- [VIEW]

const reachOf = (node: SceneNode, axis: 'x' | 'y'): readonly number[] =>
    Match.value(node).pipe(
        Match.discriminatorsExhaustive('kind')({
            group: ({ children, translateX = 0, translateY = 0 }) => children.flatMap((child) => reachOf(child, axis)).map((position) => position + { x: translateX, y: translateY }[axis]),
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

const isWithin = ({ x, y, width, height }: ChartBounds, extentOn: (axis: 'x' | 'y') => readonly number[]) =>
    Record.every({ x: [x, x + width], y: [y, y + height] } as const, ([start, end], axis) => {
        const reach = extentOn(axis);
        return reach.some((position) => position >= start) && reach.some((position) => position <= end);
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

// --- [TEXT]

const reader = Function.memoize((format: Format) => {
    const { timeZone, calendar, locale } = new Intl.DateTimeFormat(format.locales, format.dateTimeFormat).resolvedOptions();
    const hasDateFields = Object.keys(format.dateTimeFormat ?? {}).some((option) => !SETTINGS.has(option));
    const text = Match.type<ChartValue>().pipe(
        Match.when(Match.string, (value) => value),
        Match.when(Match.number, (value) => format.number(value)),
        Match.orElse((value) => {
            const instant = Temporal.Instant.fromEpochMilliseconds(value.getTime());
            const zoned = instant.toZonedDateTimeISO(timeZone);
            return format.date(instant, hasDateFields ? undefined : { dateStyle: 'medium', ...(!zoned.equals(zoned.startOfDay()) && { timeStyle: 'medium' }) });
        }),
    );
    return { text, zone: { timeZone, calendar, firstDay: Locale.firstDayOf(new Intl.Locale(locale)) } };
});

const shareOf = (anchor: NonNullable<Style['anchor']>, direction: Style['direction']) => {
    const share = { start: 0, middle: 0.5, end: 1 }[anchor];
    return direction === 'rtl' ? 1 - share : share;
};

const estimate = (line: string, { fontSize, anchor = 'start', baseline = 'auto', direction = 'ltr' }: Style) => {
    const count = (letters: RegExp) => [...line.matchAll(letters)].length;
    const wide = count(/[\p{Emoji_Presentation}\p{Ideographic}\p{Script=Hangul}\p{Script=Hiragana}\p{Script=Katakana}]/gv);
    const width = (wide + (count(/[\P{M}--\p{Cf}]/gv) - wide) * 0.55) * fontSize;
    const left = width * shareOf(anchor, direction);
    const above = { auto: 0.8, middle: 0.5, hanging: 0 }[baseline] * fontSize;
    return { left, right: width - left, above, below: fontSize - above, leading: 1.2 * fontSize };
};

const inkOf = (canvas: OffscreenCanvasRenderingContext2D, { family, size, weight, style, spacing }: typeof FONT) => {
    const read = remember(({ line, fontSize, fontWeight, baseline, direction }: { readonly line: string; readonly fontSize: number; readonly fontWeight: number | string; readonly baseline: string; readonly direction: string }) => {
        Object.assign(canvas, { font: `${style} ${fontWeight} ${fontSize}px ${family}`, letterSpacing: `${(spacing * fontSize) / size}px`, direction, textAlign: 'left', textBaseline: baseline === 'auto' ? 'alphabetic' : baseline });
        return canvas.measureText(line);
    });
    return (line: string, { fontSize, fontWeight = 0, anchor = 'start', baseline = 'auto', direction = 'ltr' }: Style) => {
        const ink = read({ line, fontSize, fontWeight: fontWeight || weight, baseline, direction });
        const shift = ink.width * shareOf(anchor, direction);
        return { left: ink.actualBoundingBoxLeft + shift, right: ink.actualBoundingBoxRight - shift, above: ink.actualBoundingBoxAscent, below: ink.actualBoundingBoxDescent, leading: ink.fontBoundingBoxAscent + ink.fontBoundingBoxDescent };
    };
};

const ruler = Function.memoize((font: typeof FONT) => {
    const canvas = typeof OffscreenCanvas === 'undefined' ? null : new OffscreenCanvas(1, 1).getContext('2d');
    const read = canvas === null ? estimate : inkOf(canvas, font);
    const leading = read('x', { fontSize: font.size }).leading / font.size;
    const measureText = (text: string, options: Style) => {
        const lines = text.split('\n');
        const rows = lines.flatMap((line, index) => (line === '' ? [] : [{ ...read(line, options), offset: placeOf(index, lines.length, options.baseline) * leading * options.fontSize }]));
        const most = (edge: (row: (typeof rows)[number]) => number) => Number.ReducerMax.combineAll(rows.map(edge));
        const left = most((row) => row.left);
        const above = most((row) => row.above - row.offset);
        return { x: -left, y: -above, width: left + most((row) => row.right), height: above + most((row) => row.below + row.offset) };
    };
    return { leading, measureText };
});

const placeOf = (index: number, count: number, baseline: SceneLabel['baseline']) => (baseline === 'middle' ? index - (count - 1) / 2 : index);

const layLabels = (nodes: readonly SceneNode[], place: (label: SceneLabel) => SceneLabel, leading: number): readonly SceneNode[] =>
    nodes.flatMap((node): readonly SceneNode[] =>
        Match.value(node).pipe(
            Match.when({ kind: 'group' }, (group) => [{ ...group, children: layLabels(group.children, place, leading) }]),
            Match.when({ kind: 'label' }, (label) => linesOf(place(label), leading)),
            Match.orElse((other) => [other]),
        ),
    );

const linesOf = (label: SceneLabel, leading: number): readonly SceneNode[] => {
    const { key, text, x, y, baseline, rotate = 0, fontSize = 0 } = label;
    const lines = text.split('\n');
    const turn = (rotate * Math.PI) / 180;
    const rows = lines.flatMap((line, index) => {
        const offset = placeOf(index, lines.length, baseline) * leading * fontSize;
        return line === '' ? [] : [{ ...label, key: `${index}`, text: line, x: x - Math.sin(turn) * offset, y: y + Math.cos(turn) * offset }];
    });
    return Array.match(rows, { onEmpty: () => [], onNonEmpty: ([row, ...more]) => [more.length === 0 ? { ...row, key } : { kind: 'group', key, children: rows }] });
};

// --- [AXES]

const same = (value: ChartValue) => (Predicate.isDate(value) ? value.getTime() : value);

const leavesOf = <Kind extends SceneNode['kind']>(nodes: readonly SceneNode[], kind: Kind) => SceneSeries.leavesOf(nodes).filter((leaf): leaf is Extract<typeof leaf, { kind: Kind }> => leaf.kind === kind);

const orderOf = ({ domain }: ResolvedScale, points: readonly ChartPoint[], value: 'xValue' | 'yValue'): Changes => {
    const places = new Map(domain.map((entry, place) => [same(entry), place]));
    const runs = Object.values(Array.groupBy(points, ({ markId }) => markId))
        .flatMap((own) => Object.values(Array.groupBy(own, ({ group }) => `${group}`)))
        .map((run) => run.flatMap((point) => Array.fromNullishOr(places.get(same(point[value])))));
    const links = new Map(runs.flatMap((run) => pairs(run).filter(([one, other]) => one !== other)).map((link) => [link.join(), link]));
    const graph = Graph.directed<ChartValue, null>((mutable) => {
        domain.forEach((entry) => {
            Graph.addNode(mutable, entry);
        });
        links.forEach(([one, other]) => {
            Graph.addEdge(mutable, one, other, null);
        });
    });
    return links.values().every(([one, other]) => one < other) || !Graph.isAcyclic(graph) ? {} : { order: Array.fromIterable(Graph.values(Graph.topo(graph))) };
};

const roomOf = ({ domain, map }: ResolvedScale, edges: readonly number[]): Changes => {
    const start = map(domain[0]);
    const end = map(domain[1]);
    const direction = Math.sign(end - start);
    const past = (from: number, sign: number) => Number.ReducerMax.combineAll([0, ...edges.map((edge) => sign * direction * (edge - from))]);
    const before = past(start, -1);
    const after = past(end, 1);
    const unit = (globalThis.Number(domain[1]) - globalThis.Number(domain[0])) / (Math.abs(end - start) - before - after);
    return before + after < 1 || !(unit > 0) ? {} : { room: [before * unit, after * unit] as const };
};

const separateLabels = ({ nodes, chart }: ChartScene, measure: (label: SceneLabel) => ChartBounds) => {
    const [, shifts] = Array.mapAccum(
        leavesOf(nodes, 'label').filter(({ key }) => key.startsWith('reference-')),
        Array.empty<ChartBounds>(),
        (placedBoxes, label) => {
            const box = measure(label);
            const inward = box.y + box.height / 2 < chart.y + chart.height / 2 ? box.height : -box.height;
            const rows = Array.makeBy(2 * placedBoxes.length + 1, (row) => ({ ...box, y: box.y + row * inward }));
            const free = rows.find((row) => placedBoxes.every((other) => row.x + row.width <= other.x || other.x + other.width <= row.x || row.y + row.height <= other.y || other.y + other.height <= row.y)) ?? box;
            return [[...placedBoxes, free], [label.key, free.y - box.y] as const];
        },
    );
    return new Map(shifts);
};

const speak = (axis: SceneFocusGuideAxis, ticks: ResolvedScale['ticks'], text: (value: ChartValue) => string): SceneFocusGuideAxis => {
    const { label } = axis;
    const native = (value: ChartValue) => [undefined, Predicate.isDate(value) ? value.toLocaleDateString() : String(value), ticks.find((tick) => same(tick.value) === same(value))?.label];
    const format = (value: ChartValue) => {
        const customText = label?.format?.(value);
        return customText === undefined || native(value).includes(customText) ? text(value) : customText;
    };
    return label === undefined ? axis : { ...axis, label: { ...label, format } };
};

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
    { width, height, font = FONT }: { readonly width: number; readonly height: number; readonly font?: typeof FONT },
    { format, theme, direction, markBudget }: (typeof ChartProvider.Environment)['Type'],
    { hidden = [], live = false, over }: { readonly hidden?: readonly string[]; readonly live?: boolean; readonly over?: (scales: StaticChartDefinition['scales']) => StaticChartDefinition['scales'] } = {},
) => {
    const defaultTheme = { ...defaultChartTheme, foreground: theme.foreground, muted: theme.muted, grid: theme.grid, background: 'transparent', palette: theme.categorical };
    const resolvedDefinition = isResponsiveChartDefinition(source) ? { ...source, ...source.chart({ width, height, defaultTheme }) } : source;
    const definition = over === undefined ? resolvedDefinition : { ...resolvedDefinition, clip: true, scales: over(resolvedDefinition.scales) };
    const { text, zone } = reader(format);
    const { leading, measureText } = ruler(font);
    const initialized = definition.marks.map((mark, markIndex) => placeMark(mark, definition).initialize({ markIndex }));
    const marks = Array.zipWith(definition.marks, initialized, (mark, ready) => ({ ...mark, initialize: () => ready }));
    const measure = (line: string, style: Style) => measureText(line, { ...style, direction }).width;
    const facts = Record.map(Record.getSomes(Record.map(definition.scales, Option.fromNullOr)), (options, id) => {
        const channel = options.channel ?? (id === 'y' ? 'y' : 'x');
        const side = options.side ?? ({ x: 'bottom', y: 'left' } as const)[channel];
        const { length, crossLength } = { x: { length: width, crossLength: height }, y: { length: height, crossLength: width } }[channel];
        const label = options.axis === false ? undefined : options.axis?.label;
        const caption = UndefinedOr.map(label, (labelOptions) => ({ fontSize: font.size, fontWeight: 600, opacity: 1, ...(Predicate.isString(labelOptions) ? { text: labelOptions } : labelOptions) }));
        const title = UndefinedOr.map(caption, (captionOptions) => fitText(captionOptions.text, { width: length - font.size, lines: side === 'top' ? 1 : 2, measure: (line) => measure(line, captionOptions) }).text);
        const values = initialized.flatMap(({ channels }) => Object.values(channels).flatMap((entry) => (entry.scale === id ? entry.values : [])));
        const axis = {
            side,
            format,
            zone,
            text,
            measure,
            leading,
            labelLines: Math.max(1, theme.labelLines),
            fontSize: font.size,
            stroke: theme.grid,
            crossLength: crossLength * theme.labelShare,
            overhang: (length * theme.labelShare) / 2,
            title: UndefinedOr.map(caption, (captionOptions) => ({ ...captionOptions, text: title?.replaceAll(/[^\n]+/gv, 'Ég') ?? '' })),
            rightToLeft: direction === 'rtl',
            empty: !values.some(Predicate.isNotNullish),
        };
        const owners = new Set(initialized.filter(({ channels }) => channels[channel]?.scale === id).map((mark) => mark.id));
        return { options, channel, side, axis, length, caption, title, owns: ({ markId }: ChartPoint) => owners.has(markId) };
    });
    const compile = (changes: Record.ReadonlyRecord<string, Changes>): ChartScene<D, X, Y> =>
        createChartScene({ ...definition, marks, scales: { ...definition.scales, ...Record.map(facts, ({ options, axis }, id) => presentScale(options, { ...axis, ...changes[id] })) } }, { width, height }, { defaultTheme, measureText, typography: { direction } });
    const first = compile({});

    const edges = (channel: 'x' | 'y', owns: (point: ChartPoint) => boolean) => leavesOf(first.nodes, 'rect').flatMap((bar) => (SceneSeries.ownersOf(bar).some(owns) ? [bar[channel], bar[channel] + { x: bar.width, y: bar.height }[channel]] : []));
    const changes = Record.map(facts, ({ options, channel, owns }, id): Changes => {
        const scale = first.scales[id];
        const inferred = Predicate.isFunction(options.scale) && !('copy' in options.scale) && scale !== undefined;
        const free = inferred && scale.type !== 'band' && scale.viewport === undefined && !('limits' in options.scale) && scale.domain.length === 2;
        return { ...(inferred && scale.type === 'band' && orderOf(scale, first.points.filter(owns), `${channel}Value`)), ...(free && roomOf(scale, edges(channel, owns))) };
    });
    const settled = Record.some(changes, (change) => Object.keys(change).length > 0) ? compile(changes) : first;

    const crowded = Record.filter(facts, ({ options, channel }, id) => {
        const labels = options.axis === false || options.axis?.tickLabels === false ? { thin: false } : options.axis?.tickLabels;
        return channel === 'x' && labels?.thin !== false && labels?.rotate === undefined && (settled.scales[id]?.ticks.some(({ value, label }) => Predicate.isString(value) && label === '') ?? false);
    });
    const ticksOf = (scene: ChartScene) => Object.keys(crowded).flatMap((id) => Array.fromNullishOr(scene.scales[id]?.ticks));
    const spacing = Number.ReducerMin.combineAll(ticksOf(settled).flatMap((ticks) => pairs(ticks, (one, other) => Math.abs(other.position - one.position))));
    const arrangements = [...theme.labelAngles.map((turn) => ({ turn })), { cuts: true }]
        .filter(({ turn = 90 }: Changes) => Record.size(crowded) > 0 && spacing * Math.abs(Math.sin((turn * Math.PI) / 180)) >= leading * font.size)
        .map((change) => compile({ ...changes, ...Record.map(crowded, (_fact, id) => ({ ...changes[id], ...change })) }))
        .filter((scene) => ticksOf(scene).every((ticks) => new Set(ticks.map(({ label }) => label).filter(Boolean)).size === ticks.length));
    const cutOff = (scene: ChartScene) => ticksOf(scene).flatMap((ticks) => ticks.filter(({ label }) => label.endsWith('…'))).length;
    const letters = (scene: ChartScene) => Number.sumAll(ticksOf(scene).flatMap((ticks) => ticks.map(({ label }) => label.replaceAll(/[\s…]/gv, '').length)));
    const fullest = Array.match(arrangements, { onEmpty: () => settled, onNonEmpty: (scenes) => Array.max(scenes, Order.mapInput(Number.Order, letters)) });
    const { focusGuides = [], ...laid } = arrangements.find((scene) => cutOff(scene) === 0) ?? fullest;

    const shifts = separateLabels(laid, (label) => measureLabel({ measureText, typography: { direction } }, label));
    const titles = new Map<string, (label: SceneLabel) => SceneLabel>(
        Object.entries(facts).flatMap(([id, { channel, length, caption, title }]) => {
            const half = caption === undefined || title === undefined ? 0 : (Number.ReducerMax.combineAll(title.split('\n').map((line) => measure(line, caption))) + font.size) / 2;
            return title === undefined ? [] : [[`${id}-label`, (label: SceneLabel): SceneLabel => ({ ...label, text: title, [channel]: Number.clamp(label[channel], { minimum: half, maximum: length - half }) })] as const];
        }),
    );
    const compiled = {
        ...laid,
        nodes: layLabels(laid.nodes, (label) => titles.get(label.key)?.(label) ?? { ...label, y: label.y + (shifts.get(label.key) ?? 0) }, leading),
        focusGuides: focusGuides.map(({ x, y, ...guide }) => ({ ...guide, ...Record.getSomes({ x: Option.map(Option.fromUndefinedOr(x), (axis) => speak(axis, laid.scales['x']?.ticks ?? [], text)), y: Option.map(Option.fromUndefinedOr(y), (axis) => speak(axis, laid.scales['y']?.ticks ?? [], text)) }) })),
    };

    const series = new SceneSeries(compiled.colors);
    const { dashes = live ? [] : DASHES, patterns, fade } = theme;
    const nth = (name: string, { length }: { readonly length: number }) => (series.slot(name) ?? 0) % length;
    const dashed = series.restyle(SceneSeries.adopt(trim(compiled.nodes.map(lone), compiled.chart), compiled.points), (leaf, name) => (leaf.kind === 'polyline' && leaf.style?.strokeDasharray === undefined ? { strokeDasharray: dashes[nth(name, dashes)] ?? '' } : {}));
    const excluded = new Set(hidden);
    const isShown = (name = '') => !excluded.has(name);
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
    return { definition, positions, scene, series, text, legend, samples: series.samples(painted(dashed)), raster: onCanvas === 0 ? null : { ...scene, nodes: nodes.slice(0, onCanvas), focusGuides: [] }, below, marks: painted(plotted.flatMap((group) => (group.kind === 'group' ? group.children : []))), above };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileScene };
