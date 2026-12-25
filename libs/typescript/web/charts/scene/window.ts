import type { ChartContinuousDomain, ChartPoint, ChartPositionScaleOptions, ChartScene, ChartValue, ConfiguredScaleLike, ResolvedScale } from '@tanstack/charts/types';
import { Array, Equal, Function, Match, Number, Option, Predicate, Record, Struct } from 'effect';
import type { ChartInspection } from '#/inspection';

// --- [VALUES] --------------------------------------------------------------------------

const EDGE = 0.5;

// --- [TYPES] ---------------------------------------------------------------------------

type Axis = 'x' | 'y';

type Interval = typeof ChartInspection.Interval.Type;

interface Categories extends Omit<ConfiguredScaleLike<ChartValue>, 'copy' | 'range'> {
    (value: ChartValue): number | undefined;
    readonly copy: () => Categories;
    readonly range: { (): readonly number[]; (values: Iterable<number>): Categories };
}

class ChartWindow {
    readonly #scene: Pick<ChartScene, 'chart' | 'points' | 'scales'>;

    readonly #places = Function.memoize((scale: ResolvedScale) => Array.sortWith(scale.domain, (value) => scale.map(value), Number.Order));

    readonly fit = Function.memoize((window: Interval): Interval => {
        const fitted = this.#mapAxes(window, 'xy', (scale, axis) => Option.flatMap(Option.fromUndefinedOr(window[axis]), (interval) => this.#overlap(scale, axis, interval)));
        return Equal.equals(fitted, window) ? window : fitted;
    });

    constructor(scene: Pick<ChartScene, 'chart' | 'points' | 'scales'>) {
        this.#scene = scene;
    }

    move(window: Interval, { origin, delta, factor }: { readonly origin: Readonly<Record<Axis, number>>; readonly delta: Readonly<Record<Axis, number>>; readonly factor: number }, axes: string): Interval {
        return this.#mapAxes(window, axes, (scale, axis, [start, end]) => {
            const [low, high] = this.#whole(axis);
            const width = Number.clamp((end - start) / factor, { minimum: Math.min(this.#least(scale, axis), high - low), maximum: high - low });
            const first = Number.clamp(start + origin[axis] * (end - start) - width * (origin[axis] + delta[axis]), { minimum: low, maximum: high - width });
            return this.#values(scale, axis, [first, first + width], Math.sign(1 - factor), factor === 1 ? undefined : start + origin[axis] * (end - start));
        });
    }

    reveal(window: Interval, point: Pick<ChartPoint, Axis>): Interval {
        return this.#mapAxes(window, 'xy', (scale, axis, [start, end]) => {
            const half = scale.invert === undefined ? this.#step(scale, axis) / 2 : 0;
            const first = Number.clamp(start, { minimum: point[axis] + half - (end - start), maximum: point[axis] - half });
            return first === start ? Option.fromUndefinedOr(window[axis]) : this.#values(scale, axis, [first, first + end - start], 0);
        });
    }

    room(window: Interval, axis: Axis): { readonly minimum: number; readonly maximum: number } {
        const [low, high] = this.#whole(axis);
        const [start, end] = Option.match(this.#scale(axis), { onNone: () => [low, high] as const, onSome: (scale) => this.#span(scale, axis, window) });
        const zoom = (high - low) / (end - start);
        return { minimum: (end - high) * zoom, maximum: (start - low) * zoom };
    }

    over(scales: Readonly<Record<string, ChartPositionScaleOptions | null>>, window: Interval): Readonly<Record<string, ChartPositionScaleOptions | null>> {
        return Record.map(scales, (options, id) => {
            const interval = window[options?.channel ?? (id === 'y' ? 'y' : 'x')];
            const domain = this.#scene.scales[id]?.domain;
            return Match.value(interval).pipe(
                Match.when(isContinuous, (visibleDomain) => (options === null ? null : { ...options, viewport: { domain: visibleDomain } })),
                Match.when(Match.defined, (visibleDomain) => (options === null || domain === undefined ? options : stretchCategories(options, domain, visibleDomain))),
                Match.orElse(() => options),
            );
        });
    }

    #mapAxes(window: Interval, axes: string, change: (scale: ResolvedScale, axis: Axis, span: readonly [number, number]) => Option.Option<readonly [ChartValue, ChartValue]>): Interval {
        const next = (axis: Axis) => Option.match(axes.includes(axis) ? this.#scale(axis) : Option.none(), { onNone: () => Option.fromUndefinedOr(window[axis]), onSome: (scale) => change(scale, axis, this.#span(scale, axis, window)) });
        return Record.getSomes({ x: next('x'), y: next('y') });
    }

    #scale(axis: Axis): Option.Option<ResolvedScale> {
        return Option.filter(Record.get(this.#scene.scales, axis), ({ type }) => type !== 'none');
    }

    #whole(axis: Axis): readonly [number, number] {
        const { x, y, width, height } = this.#scene.chart;
        return axis === 'x' ? [x, x + width] : [y, y + height];
    }

    #step(scale: ResolvedScale, axis: Axis): number {
        const [low, high] = this.#whole(axis);
        return Math.min(closest(scale.domain.map((value) => scale.map(value))), high - low);
    }

    #least(scale: ResolvedScale, axis: Axis): number {
        return scale.invert === undefined ? this.#step(scale, axis) : 2 * closest(this.#scene.points.map((point) => point[axis]));
    }

    #overlap({ domain, invert, map, ...scale }: ResolvedScale, axis: Axis, [from, to]: readonly [ChartValue, ChartValue]): Option.Option<readonly [ChartValue, ChartValue]> {
        const [low, high] = this.#whole(axis);
        const isKnown = (value: ChartValue) => (invert === undefined ? domain.some((entry) => Equal.equals(entry, value)) : globalThis.Number.isFinite(map(value)));
        const clampToPlot = (value: ChartValue) => Number.clamp(map(value), { minimum: low, maximum: high });
        const isPast = (value: ChartValue) => Math.abs(map(value) - clampToPlot(value)) > EDGE;
        const isLost = invert === undefined ? !isKnown(from) && !isKnown(to) : !isKnown(from) || !isKnown(to) || ((isPast(from) || isPast(to)) && Math.abs(clampToPlot(from) - clampToPlot(to)) < this.#least({ ...scale, domain, invert, map }, axis));
        const nearest = (value: ChartValue, edge: ChartValue | undefined) =>
            Match.value({ isKnown: isKnown(value), invert }).pipe(
                Match.when({ invert: Match.defined }, ({ invert: read }) => (isPast(value) ? read(clampToPlot(value)) : value)),
                Match.when({ isKnown: true }, () => value),
                Match.orElse(() => edge),
            );
        return isLost ? Option.none() : Option.all([Option.fromUndefinedOr(nearest(from, domain[0])), Option.fromUndefinedOr(nearest(to, domain.at(-1)))]);
    }

    #span(scale: ResolvedScale, axis: Axis, window: Interval): readonly [number, number] {
        const [low, high] = this.#whole(axis);
        const half = scale.invert === undefined ? this.#step(scale, axis) / 2 : 0;
        const ends = window[axis]?.map((value) => scale.map(value)) ?? [];
        const clampToPlot = Number.clamp({ minimum: low, maximum: high });
        return ends.length === 2 && ends.every(globalThis.Number.isFinite) ? [clampToPlot(Number.ReducerMin.combineAll(ends) - half), clampToPlot(Number.ReducerMax.combineAll(ends) + half)] : [low, high];
    }

    #values(scale: ResolvedScale, axis: Axis, [first, last]: readonly [number, number], trend: number, center = (first + last) / 2): Option.Option<readonly [ChartValue, ChartValue]> {
        const [low, high] = this.#whole(axis);
        const places = this.#places(scale);
        const step = this.#step(scale, axis);
        const share = (last - first) / step;
        const count = Number.clamp(trend === 0 ? Math.round(share) : trend * Math.ceil(trend * share - 0.01), { minimum: 1, maximum: places.length });
        const anchorIndex = Number.clamp(Math.floor((center - low) / step), { minimum: 0, maximum: places.length - 1 });
        const nearest = Number.clamp(Math.round(((first + last) / 2 - low) / step - count / 2), { minimum: 0, maximum: places.length - count });
        const start = Number.clamp(nearest, { minimum: anchorIndex - count + 1, maximum: anchorIndex });
        const [from, to] = scale.invert === undefined ? [places[start], places[start + count - 1]] : [scale.invert(first), scale.invert(last)];
        const whole = scale.invert === undefined ? count === places.length : last - first >= high - low;
        const ascends = Equal.equals(places[0], scale.domain[0]);
        return whole || from === undefined || to === undefined ? Option.none() : Option.some(ascends ? [from, to] : [to, from]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContinuous = (interval: readonly [ChartValue, ChartValue] | undefined): interval is ChartContinuousDomain => interval?.every(Predicate.not(Predicate.isString)) ?? false;

const closest = (positions: readonly number[]): number => {
    const ordered = Array.sort([...new Set(positions)], Number.Order);
    return Number.ReducerMin.combineAll(Array.zipWith(ordered, ordered.slice(1), (one, next) => next - one));
};

const stretch = (scale: Categories, [first, last]: readonly [number, number]): Categories => {
    const { copy, range } = scale;
    const count = last - first + 1;
    return Object.assign(scale, {
        copy: () => stretch(copy(), [first, last]),
        range: (values?: Iterable<number>) => {
            const [from = 0, to = 0] = values ?? [];
            const length = (to - from) / count;
            return values === undefined ? range() : range([from - first * length, from + (scale.domain().length - first) * length]);
        },
    });
};

const narrow = (scale: unknown, ends: readonly [number, number]): ChartPositionScaleOptions['scale'] =>
    Match.value(scale).pipe(
        Match.when(
            (source: unknown): source is Categories => Predicate.isFunction(source) && 'copy' in source,
            (configured) => stretch(configured.copy(), ends),
        ),
        Match.when(
            (source: unknown): source is () => unknown => Predicate.isFunction(source),
            (factory) => () => narrow(factory(), ends),
        ),
        Match.orElseAbsurd,
    );

const stretchCategories = ({ scale, axis = {}, ...options }: ChartPositionScaleOptions, domain: readonly ChartValue[], interval: readonly [ChartValue, ChartValue]): ChartPositionScaleOptions => {
    const ends = interval.map((value) => domain.findIndex((entry) => Equal.equals(entry, value)));
    const first = Number.ReducerMin.combineAll(ends);
    const last = Number.ReducerMax.combineAll(ends);
    const visible = domain.slice(first, last + 1);
    const { ticks = {} } = axis === false ? {} : axis;
    const values = ticks === false ? visible : (ticks.values?.filter((value) => visible.some((entry) => Equal.equals(entry, value))) ?? visible);
    return { ...options, axis: axis === false ? false : { ...axis, ticks: ticks === false ? false : { ...Struct.omit(ticks, ['count', 'spacing']), values } }, scale: narrow(scale, [first, last]) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartWindow };
