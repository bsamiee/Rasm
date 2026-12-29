import { resolveChartFocusStrategy } from '@tanstack/charts/cursor/host';
import { findNearestPoint, viewportInteractionPoints } from '@tanstack/charts/scene';
import type { ChartFocusStrategy, ChartPoint, ChartScene, ChartValue, StaticChartDefinition } from '@tanstack/charts/types';
import { difference, group, least } from 'd3-array';
import { Array, Number, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { SceneSeries } from '#/scene/series';
import { ChartWindow } from '#/scene/window';

// --- [VALUES] --------------------------------------------------------------------------

const ENDS = { Home: 0, End: -1 };

const MOVES = { ArrowLeft: ['x', -1], ArrowRight: ['x', 1], ArrowUp: ['y', -1], ArrowDown: ['y', 1] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Reading<D, X extends ChartValue, Y extends ChartValue> extends Pick<ChartPoint, 'x' | 'y'> {
    readonly value: ChartValue;
    readonly points: readonly ChartPoint<D, X, Y>[];
}

class ChartInspection<D, X extends ChartValue, Y extends ChartValue> {
    static readonly move = (key: string) => Record.get<string>(key)(MOVES);

    static readonly Key = Schema.Literals([...Struct.keys(MOVES), ...Struct.keys(ENDS)]);

    static readonly Value = Schema.Union([Schema.String, Schema.Finite, Schema.Date]);

    static readonly Position = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

    static readonly Axes = Schema.Literals([...Struct.keys(this.Position.fields), 'xy']);

    static readonly Interval = Schema.Struct(Struct.Record(Struct.keys(this.Position.fields), Schema.optionalKey(Schema.Tuple([this.Value, this.Value]))));

    static readonly Target = Schema.Struct({ value: this.Value, key: Schema.optionalKey(Schema.String) });

    static target({ value, points: [first] }: { readonly value: ChartValue; readonly points: readonly ChartPoint[] }): typeof ChartInspection.Target.Type {
        return { value, ...(first !== undefined && { key: first.key }) };
    }

    readonly axis: 'x' | 'y';

    readonly scene: ChartScene<D, X, Y>;

    readonly #points: readonly ChartPoint<D, X, Y>[];

    readonly #alike: (point: ChartPoint<D, X, Y>) => readonly ChartPoint<D, X, Y>[];

    readonly range: ChartWindow;

    readonly #missing: () => readonly Reading<D, X, Y>[];

    readonly #ordered: boolean;

    readonly #reach: number;

    readonly #strategy: ChartFocusStrategy<D, X, Y>;

    #gaps: readonly Reading<D, X, Y>[] | undefined;

    #stops: readonly Reading<D, X, Y>[] | undefined;

    constructor(
        scene: ChartScene<D, X, Y>,
        { focus = 'nearest', maxFocusDistance, spatialIndex }: Pick<StaticChartDefinition<D, X, Y>, 'focus' | 'maxFocusDistance' | 'spatialIndex'>,
        { extensions, positions }: { readonly extensions: ReadonlySet<unknown>; readonly positions: (axis: 'x' | 'y') => readonly ChartValue[] },
    ) {
        this.scene = scene;
        this.range = new ChartWindow(scene);
        this.axis = focus === 'group-y' || focus === 'nearest-y' ? 'y' : 'x';
        const points = viewportInteractionPoints(scene).filter((point) => this.#inPlot(point[this.axis]));
        this.#points = focus === false ? [] : points.filter(({ datum }) => !extensions.has(datum));
        const valueOf = (point: ChartPoint<D, X, Y>) => point[`${this.axis}Value`];
        const byValue = group(this.#points, valueOf);
        this.#alike = Predicate.isString(focus) ? (point) => byValue.get(valueOf(point)) ?? [] : () => this.#points;
        const preset = Option.fromUndefinedOr(resolveChartFocusStrategy(focus));
        this.#reach = maxFocusDistance ?? (Option.isSome(preset) ? Number.Number.POSITIVE_INFINITY : 48);
        const { scale } = this.range.bounds(this.axis);
        const gaps = () => {
            const values = scale?.invert === undefined ? (scale?.domain ?? []) : positions(this.axis);
            return [...difference<ChartValue>(values, points.map(valueOf))].flatMap((value) => {
                const coordinate = scale?.map(value) ?? Number.Number.NaN;
                return this.#inPlot(coordinate) ? [{ value, points: [], x: scene.chart.x, y: scene.chart.y, [this.axis]: coordinate }] : [];
            });
        };
        this.#ordered = typeof focus === 'object' || this.#points.some(Predicate.hasProperty('steps'));
        this.#missing = Option.isNone(preset) || this.#ordered ? () => [] : gaps;
        const index = spatialIndex?.(this.#points, { scene });
        const nearest: ChartFocusStrategy<D, X, Y> = { resolve: (_points, { x, y, maxDistance }) => Array.fromNullishOr(index === undefined ? findNearestPoint(scene, x, y, maxDistance, this.#points) : index.findNearest(x, y, maxDistance)), group: (_points, { point }) => [point], navigation: (own) => own };
        this.#strategy = Option.getOrElse(preset, () => nearest);
    }

    get stops(): readonly Reading<D, X, Y>[] {
        const walked = () => this.#strategy.navigation(this.#points).map((point) => this.#read(point));
        this.#stops ??= this.#ordered ? walked() : Array.sortWith([...walked(), ...this.#empty], (reading) => reading[this.axis], Number.Order);
        return this.#stops;
    }

    probe(position: typeof ChartInspection.Position.Type): Option.Option<Reading<D, X, Y>> {
        const distance = (reading: Reading<D, X, Y>) => Math.abs(reading[this.axis] - position[this.axis]);
        const hitPoint = findNearestPoint(this.scene, position.x, position.y, 0, this.#points);
        const pointReadings = (hitPoint === null ? this.#strategy.resolve(this.#points, { ...position, maxDistance: this.#reach }) : [hitPoint]).slice(0, 1).map((point) => this.#read(point));
        return Option.fromUndefinedOr(least([...pointReadings, ...this.#empty.filter((reading) => distance(reading) <= this.#reach)], distance));
    }

    locate({ value, key }: typeof ChartInspection.Target.Type): Option.Option<Reading<D, X, Y>> {
        const { chart } = this.scene;
        return Array.findFirst(this.#points, (point) => point.key === key).pipe(
            Option.map((point) => this.#read(point)),
            Option.orElse(() => Array.findFirst(this.stops, (stop) => stop.value.valueOf() === value.valueOf())),
            Option.orElse(() => {
                const coordinate = this.range.bounds(this.axis).scale?.map(value) ?? Number.Number.NaN;
                const inRange = Number.between(coordinate, { minimum: this.stops[0]?.[this.axis] ?? 0, maximum: this.stops.at(-1)?.[this.axis] ?? 0 });
                return inRange ? this.probe({ x: chart.x, y: chart.y, [this.axis]: coordinate }) : Option.none();
            }),
        );
    }

    step(current: Option.Option<Reading<D, X, Y>>, key: string): Option.Option<Reading<D, X, Y>> {
        const { stops, axis } = this;
        const move = ([moveAxis, sign]: readonly ['x' | 'y', 1 | -1]) =>
            Option.match(current, {
                onNone: () => (sign > 0 ? Array.head(stops) : Array.last(stops)),
                onSome: (from) => {
                    const isCrossAxis = moveAxis !== axis && from.points.length > 1;
                    const ahead = (isCrossAxis ? from.points.map((point) => this.#read(point)) : stops).filter((stop) => sign * (stop[moveAxis] - from[moveAxis]) > 0);
                    const nearest = Option.fromUndefinedOr(
                        least(
                            ahead,
                            Order.mapInput(Order.Tuple([Number.Order, Number.Order]), (stop) => [Math.abs(stop[moveAxis] - from[moveAxis]), Math.hypot(stop.x - from.x, stop.y - from.y)] as const),
                        ),
                    );
                    const same = Option.flatMap(nearest, ({ points }) => Array.findFirst(points, (point) => !isCrossAxis && point.group === from.points[0]?.group));
                    return Option.orElse(
                        Option.map(same, (point) => this.#read(point)),
                        () => nearest,
                    );
                },
            });
        const neighbor = Option.flatMap(current, ({ points: [from] }) => {
            const target = Predicate.hasProperty(from, 'steps') && Predicate.hasProperty(from.steps, key) ? from.steps[key] : undefined;
            return target === undefined ? Option.none() : Array.findFirst(this.#points, (point) => point.key === target);
        });
        return Record.get<string>(key)(ENDS).pipe(
            Option.flatMap((index) => Option.fromUndefinedOr(stops.at(index))),
            Option.orElse(() => Option.map(neighbor, (point) => this.#read(point))),
            Option.orElse(() => Option.flatMap(ChartInspection.move(key), move)),
        );
    }

    after(reading: Reading<D, X, Y>): Record.ReadonlyRecord<'x' | 'y' | 'width' | 'height', number> {
        const { axis, scene } = this;
        const { chart, nodes } = scene;
        const length = axis === 'x' ? 'width' : 'height';
        const {
            whole: [start, end],
            scale,
        } = this.range.bounds(axis);
        const read = new Set<unknown>(reading.points.map(({ datum }) => datum));
        const sides = SceneSeries.leavesOf(nodes).flatMap((leaf) => (leaf.kind === 'rect' && SceneSeries.ownersOf(leaf).some(({ datum }) => read.has(datum)) ? [leaf[axis], leaf[axis] + leaf[length]] : []));
        const rises = scale === undefined || scale.map(scale.domain[0]) <= scale.map(scale.domain.at(-1));
        const edge = (rises ? Number.ReducerMax : Number.ReducerMin).combineAll([reading[axis], ...sides]);
        return { ...chart, [axis]: rises ? edge : start, [length]: rises ? end - edge : edge - start };
    }

    interval(axes: typeof ChartInspection.Axes.Type, ends: Record.ReadonlyRecord<'x' | 'y', readonly [number, number]>): typeof ChartInspection.Interval.Type {
        return this.range.interval(axes, ends);
    }

    brush(axes: typeof ChartInspection.Axes.Type, committed: typeof ChartInspection.Interval.Type, drag: { readonly from: typeof ChartInspection.Position.Type; readonly to: typeof ChartInspection.Position.Type; readonly grip: number } | null): Record.ReadonlyRecord<'x' | 'y', readonly [number, number]> {
        const rangeOf = (axis: 'x' | 'y'): readonly [number, number] => {
            const { whole, clamp, scale } = this.range.bounds(axis);
            const half = (scale?.bandwidth ?? 0) / 2;
            const [first, last] = committed[axis]?.map((value) => clamp(scale?.map(value) ?? 0)).toSorted(Number.Order) ?? [];
            const selected = first === undefined || last === undefined ? undefined : ([first - half, last + half] as const);
            const [start = whole[0], end = whole[1]] = drag === null ? [] : resizeInterval(selected, drag.from[axis], drag.to[axis], drag.grip).map(clamp).toSorted(Number.Order);
            return drag === null || !axes.includes(axis) ? (selected ?? whole) : [start, end];
        };
        return { x: rangeOf('x'), y: rangeOf('y') };
    }

    #read(point: ChartPoint<D, X, Y>): Reading<D, X, Y> {
        return { value: point[`${this.axis}Value`], points: this.#strategy.group(this.#alike(point), { point }), x: point.x, y: point.y };
    }

    get #empty(): readonly Reading<D, X, Y>[] {
        this.#gaps ??= this.#missing();
        return this.#gaps;
    }

    #inPlot(position: number): boolean {
        const {
            whole: [start, end],
        } = this.range.bounds(this.axis);
        return Number.between(position, { minimum: Math.floor(start), maximum: Math.ceil(end) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resizeInterval = (selected: readonly [number, number] | undefined, from: number, to: number, grip: number): readonly number[] => {
    const [low, high] = selected ?? [from, to];
    const inside = from > low && from < high;
    const reach = inside ? Math.min(grip, (high - low) / 3) : grip;
    const edge = selected?.findIndex((position) => Math.abs(from - position) <= reach) ?? -1;
    const shifted = inside ? [low + to - from, high + to - from] : [from, to];
    return edge >= 0 ? [low, high].with(edge, to) : shifted;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartInspection };
