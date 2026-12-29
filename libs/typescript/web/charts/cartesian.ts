import { crosshair } from '@tanstack/charts/crosshair';
import type { ChartMarkPointX, ChartMarkPointY, ChartMarkScaleX, ChartMarkScaleY } from '@tanstack/charts/mark/scale-values';
import { ruleX, ruleY } from '@tanstack/charts/rule';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scalePoint } from '@tanstack/charts/scales/point';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defaultChartTheme } from '@tanstack/charts/scene';
import type { ChartAxisValue, ChartDefinitionOptions, ChartMark, ChartMarkDatum, ChartPoint, ChartPositionScaleOptions, ChartSpec, ChartValue, InitializedMark, SceneNode, StaticChartDefinition } from '@tanstack/charts/types';
import { Array, Function, Match, Number, Predicate, Record } from 'effect';
import { SceneSeries } from '#/scene/series';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = ['x', 'y'] as const;

const PLOT = { x: 0, y: 0, width: 1, height: 1 } as const;

const UNPAINTED = { type: 'none', domain: [], range: [], map: () => '' };

const SIDES = { x: 'top', y: 'right' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Mark = ChartMark<unknown, ChartValue, ChartValue, ChartValue, ChartValue, string, string>;

interface Bands {
    readonly padding?: number;
    readonly minimum?: number;
}

interface CartesianOptions<Marks extends readonly Mark[]> extends Omit<ChartDefinitionOptions<ChartMarkDatum<Marks[number]>, ChartMarkPointX<Marks[number]>, ChartMarkPointY<Marks[number]>>, 'cursor'>, Omit<ChartSpec, 'marks' | 'scales'> {
    readonly scales?: { readonly x?: Partial<ChartPositionScaleOptions<ChartAxisValue<ChartMarkScaleX<Marks[number]>>>> | null; readonly y?: Partial<ChartPositionScaleOptions<ChartAxisValue<ChartMarkScaleY<Marks[number]>>>> | null } & Record.ReadonlyRecord<string, Partial<ChartPositionScaleOptions> | null>;
    readonly cursor?: false;
    readonly bands?: Bands;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

const readingOf = (node: SceneNode) => ('interaction' in node ? node.interaction : undefined);

const isPath = (node: SceneNode) => (node.kind === 'area' || node.kind === 'polyline') && SceneSeries.ownersOf(node).length > 0;

const lookAt = ({ channels, focus, postDomain = Function.identity, render, resolveLayout }: InitializedMark) => {
    const bandScaleIds = new Set<string>();
    const place = (value: unknown) => (Predicate.isString(value) ? 0 : globalThis.Number(value));
    const scaleOf = (id: string) => ({
        id,
        type: 'none',
        domain: [],
        ticks: [],
        map: place,
        get bandwidth() {
            bandScaleIds.add(id);
            return 1;
        },
    });
    const scales = Record.fromIterableWith(Object.values(channels), ({ scale = 'color' }) => [scale, scaleOf(scale)]);
    const draws = resolveLayout === undefined && focus === undefined;
    const { nodes } = draws ? postDomain(render({ markIndex: 0, surface: PLOT, chart: PLOT, scales, theme: defaultChartTheme, color: UNPAINTED.map, colors: UNPAINTED, layout: {} })) : { nodes: [] };
    return { bandScaleIds, leaves: SceneSeries.leavesOf(nodes) };
};

const dotRead = ({ channels, id, render }: InitializedMark): ChartMark<never, never, never> => ({
    initialize: () => ({
        id: `${id}:read`,
        channels,
        focus: { match: 'group' },
        render: (surface) => {
            const points = SceneSeries.leavesOf(render(surface).nodes).filter(isPath).flatMap(SceneSeries.ownersOf);
            const inkOf = ({ color, group }: ChartPoint) => (color.startsWith('url(') ? surface.color(group) : color);
            return { nodes: points.map((point) => ({ kind: 'dot', key: point.key, x: point.x, y: point.y, radius: 5, style: { fill: 'var(--ts-chart-focus-fill, Canvas)', stroke: inkOf(point), strokeWidth: 2.5 } })), focusAnchors: points };
        },
    }),
});

// --- [SCALES]

const isFactory = (scale: unknown): scale is () => unknown => Predicate.isFunction(scale) && !('copy' in scale);

const inferScale = (values: readonly unknown[], { padding = 0.2, minimum = 3 }: Bands, { usesBandwidth, isFocusAxis }: { readonly usesBandwidth: boolean; readonly isFocusAxis: boolean }) =>
    Match.value({ hasNames: values.some(Predicate.isString), hasDates: values.some(Predicate.isDate), hasNumbers: values.some(Predicate.isNumber), usesBandwidth, isFocusAxis }).pipe(
        Match.when({ hasNames: false, hasDates: true }, () => scaleUtc),
        Match.when({ hasNames: false, hasNumbers: true }, () => scaleLinear),
        Match.when(
            { usesBandwidth: true, isFocusAxis: true },
            () => () =>
                scaleBand<ChartValue>()
                    .paddingInner(padding)
                    .paddingOuter(padding + Number.max(0, minimum - new Set(values).size) / 2),
        ),
        Match.when({ usesBandwidth: true }, () => () => scaleBand<ChartValue>()),
        Match.orElse(() => () => scalePoint<ChartValue>().padding(isFocusAxis ? 0 : 0.5)),
    );

const overlay = <Derived extends { readonly axis: { readonly line: boolean; readonly ticks: { readonly size?: number } } }>(derived: Derived, { axis = {}, ...options }: Partial<ChartPositionScaleOptions>) => ({
    ...derived,
    ...options,
    axis: axis === false ? axis : { ...derived.axis, ...axis, ticks: axis.ticks === false ? axis.ticks : { ...derived.axis.ticks, ...axis.ticks } },
});

const deriveScales = (ready: readonly InitializedMark[], scaleOptions: Record.ReadonlyRecord<string, Partial<ChartPositionScaleOptions> | null>, bands: Bands, { focusAxis, bandScaleIds }: { readonly focusAxis: 'x' | 'y' | undefined; readonly bandScaleIds: ReadonlySet<string> }) => {
    const channels = ready.flatMap((mark) => Object.entries(mark.channels)).flatMap(([name, { scale = '', values, includeZero = false }]) => AXES.filter((axis) => name === axis || name.endsWith(`:${axis}`)).map((channel) => ({ scale, channel, values, includeZero })));
    const byScale = Array.groupBy(channels, ({ scale }) => scale);
    const scales = Array.dedupe([...AXES, ...Object.keys(byScale), ...Object.keys(scaleOptions)]).map((id) => {
        const { [id]: own = [] } = byScale;
        const { [id]: ownOptions = {} } = scaleOptions;
        const channel = AXES.find((axis) => [id, ownOptions?.channel, ...own.map((entry) => entry.channel)].includes(axis)) ?? 'x';
        const values = own.flatMap((entry) => entry.values);
        const scale = ownOptions?.scale ?? inferScale(values, bands, { usesBandwidth: bandScaleIds.has(id), isFocusAxis: focusAxis === channel });
        const inferred = isFactory(scale);
        const instance: unknown = inferred ? scale() : scale;
        const isMeasure = channel !== focusAxis && values.some(Predicate.isNumber) && Predicate.hasProperty(instance, 'ticks');
        const numbers = isMeasure ? values.filter(Predicate.isNumber) : [];
        const crossesZero = numbers.some((value) => value < 0) && (own.some(({ includeZero }) => includeZero) || numbers.some((value) => value >= 0));
        return { id, ownOptions, channel, scale, isMeasure, crossesZero, nice: isMeasure && inferred && Predicate.hasProperty(instance, 'nice'), isBand: Predicate.hasProperty(instance, 'bandwidth') };
    });
    const zeros = scales.filter(({ id, channel, crossesZero }) => id === channel && crossesZero);
    const options = scales.map(({ id, ownOptions, channel, scale, isMeasure, nice, isBand }) => {
        const place = scales.filter((other) => other.channel === channel).findIndex((other) => other.id === id);
        const axis = { line: !isMeasure && zeros.every((zero) => zero.channel === channel), ticks: { ...((isMeasure || isBand) && { size: 0 }) } };
        const derived = { scale, ...(id !== channel && { channel }), ...(place % 2 === 1 && { side: SIDES[channel] }), nice, grid: isMeasure && place === 0, axis };
        return [id, ownOptions === null || (!(id in byScale) && ownOptions.scale === undefined) ? null : overlay(derived, ownOptions)] as const;
    });
    return { scales: { x: null, y: null, ...Record.fromEntries(options) }, zeros, banded: scales.some(({ id, isBand }) => id === focusAxis && isBand && bandScaleIds.has(id)) };
};

// --- [CHART]

const cartesian = <const Marks extends readonly Mark[]>(
    marks: Marks,
    { scales: scaleOptions = {}, bands = {}, cursor, ...options }: CartesianOptions<Marks> = {},
): StaticChartDefinition<ChartMarkDatum<Marks[number]>, ChartMarkPointX<Marks[number]>, ChartMarkPointY<Marks[number]>> & { readonly scales: Record.ReadonlyRecord<'x' | 'y', ChartPositionScaleOptions | null> } => {
    const ready = marks.map((mark, markIndex) => mark.initialize({ markIndex }));
    const looks = ready.map(lookAt);
    const leaves = looks.flatMap((look) => look.leaves);
    const affinities = new Set(leaves.map((leaf) => readingOf(leaf)?.affinity));
    const focusAxis = AXES.find((axis) => affinities.has(axis));
    const { scales, zeros, banded } = deriveScales(ready, scaleOptions, bands, { focusAxis, bandScaleIds: new Set(looks.flatMap((look) => [...look.bandScaleIds])) });

    const hasSeveralSeries = new Set(leaves.flatMap(SceneSeries.ownersOf).map(({ group }) => group)).size > 1;
    const hasCursor = cursor !== false && focusAxis !== undefined && !ready.some(({ focusGuideOnly }) => focusGuideOnly);
    const guide = banded ? { band: true } : true;
    const pathMarks = focusAxis === undefined || options.focusRing !== undefined ? [] : Array.zip(ready, looks).filter(([, look]) => look.leaves.some(isPath));
    return {
        ...(focusAxis !== undefined && { focusRing: false, focus: `${hasSeveralSeries ? 'group' : 'nearest'}-${focusAxis}` as const }),
        ...options,
        marks: [
            ...(hasCursor ? [crosshair({ id: 'cursor', x: focusAxis === 'x' && guide, y: focusAxis === 'y' && guide })] : []),
            ...zeros.map(({ id, channel }) => (channel === 'x' ? ruleX([0], { id: `zero:${id}` }) : ruleY([0], { id: `zero:${id}` }))),
            ...Array.zip(marks, ready).map(([mark, own]) => ({ ...mark, initialize: () => own })),
            ...pathMarks.map(([own]) => dotRead(own)),
        ],
        scales,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cartesian };
