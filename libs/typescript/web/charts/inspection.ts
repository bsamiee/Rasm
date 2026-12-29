import { resolveChartFocusStrategy } from '@tanstack/charts/cursor/host';
import { findNearestPoint, viewportInteractionPoints } from '@tanstack/charts/scene';
import type { ChartFocusStrategy, ChartPoint, ChartScene, ChartValue, ResolvedScale, StaticChartDefinition } from '@tanstack/charts/types';
import { Array, Match, Number, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import { SceneSeries } from '#/scene/series';

// --- [VALUES] --------------------------------------------------------------------------

const ENDS = { Home: 0, End: -1 };

const MOVES = { ArrowLeft: ['x', -1], ArrowRight: ['x', 1], ArrowUp: ['y', -1], ArrowDown: ['y', 1] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Value = Schema.Union([Schema.String, Schema.Finite, Schema.Date]);

const Axes = Schema.Literals(['x', 'y', 'xy']);

const Position = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Interval = Schema.Struct({ x: Schema.optionalKey(Schema.Tuple([Value, Value])), y: Schema.optionalKey(Schema.Tuple([Value, Value])) });

const Target = Schema.Struct({ value: Value, key: Schema.optionalKey(Schema.String) });

interface Reading<D, X extends ChartValue, Y extends ChartValue> extends Pick<ChartPoint, 'x' | 'y'> {
    readonly value: ChartValue;
    readonly points: readonly ChartPoint<D, X, Y>[];
}

class ChartInspection<D, X extends ChartValue, Y extends ChartValue> {
    static readonly move = (key: string) => Record.get<string>(key)(MOVES);

    static readonly Key = Schema.Literals([...Struct.keys(MOVES), ...Struct.keys(ENDS)]);

    static readonly Axes = Axes;

    static readonly Position = Position;

    static readonly Interval = Interval;

    static readonly Target = Target;

    static readonly Value = Value;

    readonly axis: 'x' | 'y';

    readonly scene: ChartScene<D, X, Y>;

    readonly #points: readonly ChartPoint<D, X, Y>[];

    readonly #alike: (point: ChartPoint<D, X, Y>) => readonly ChartPoint<D, X, Y>[];

    readonly #supplied: () => readonly ChartValue[];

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
        this.axis = focus === 'group-y' || focus === 'nearest-y' ? 'y' : 'x';
        const points = viewportInteractionPoints(scene).filter((point) => this.#inPlot(point[this.axis]));
        this.#points = focus === false ? [] : points.filter(({ datum }) => !extensions.has(datum));
        const valueOf = (point: ChartPoint<D, X, Y>) => keyOf(point[`${this.axis}Value`]);
        const byValue = Map.groupBy(this.#points, valueOf);
        this.#alike = Predicate.isString(focus) ? (point) => byValue.get(valueOf(point)) ?? [] : () => this.#points;
        const preset = Option.fromUndefinedOr(resolveChartFocusStrategy(focus));
        this.#reach = maxFocusDistance ?? (Option.isSome(preset) ? Number.Number.POSITIVE_INFINITY : 48);
        this.#supplied = () => {
            const pointKeys = new Set(points.map(valueOf));
            const values = Option.match(this.#scale(this.axis), { onNone: () => [], onSome: ({ invert, domain }) => (invert === undefined ? domain : positions(this.axis)) });
            return Option.isNone(preset) || this.#ordered ? [] : [...new Map(values.map((value) => [keyOf(value), value])).values()].filter((value) => !pointKeys.has(keyOf(value)));
        };
        const index = spatialIndex?.(this.#points, { scene });
        const nearest: ChartFocusStrategy<D, X, Y> = { resolve: (_points, { x, y, maxDistance }) => Array.fromNullishOr(index === undefined ? findNearestPoint(scene, x, y, maxDistance, this.#points) : index.findNearest(x, y, maxDistance)), group: (_points, { point }) => [point], navigation: (own) => own };
        this.#ordered = typeof focus === 'object' || this.#points.some(Predicate.hasProperty('steps'));
        this.#strategy = Option.getOrElse(preset, () => nearest);
    }

    get stops(): readonly Reading<D, X, Y>[] {
        const walked = () => this.#strategy.navigation(this.#points).map((point) => this.#read(point));
        this.#stops ??= this.#ordered ? walked() : Array.sortWith([...walked(), ...this.#empty], (reading) => reading[this.axis], Number.Order);
        return this.#stops;
    }

    probe(position: typeof Position.Type): Option.Option<Reading<D, X, Y>> {
        const distance = (reading: Reading<D, X, Y>) => Math.abs(reading[this.axis] - position[this.axis]);
        const hitPoint = findNearestPoint(this.scene, position.x, position.y, 0, this.#points);
        const pointReadings = (hitPoint === null ? this.#strategy.resolve(this.#points, { ...position, maxDistance: this.#reach }) : [hitPoint]).slice(0, 1).map((point) => this.#read(point));
        return least([...pointReadings, ...this.#empty.filter((reading) => distance(reading) <= this.#reach)], Order.mapInput(Number.Order, distance));
    }

    locate({ value, key }: typeof Target.Type): Option.Option<Reading<D, X, Y>> {
        const { chart } = this.scene;
        const coordinate = this.#coordinateOf(value);
        const isInRange = Number.between({ minimum: this.stops[0]?.[this.axis] ?? 0, maximum: this.stops.at(-1)?.[this.axis] ?? 0 });
        return Array.findFirst(this.#points, (point) => point.key === key).pipe(
            Option.map((point) => this.#read(point)),
            Option.orElse(() => Array.findFirst(this.stops, (stop) => keyOf(stop.value) === keyOf(value))),
            Option.orElse(() => (isInRange(coordinate) ? this.probe({ x: chart.x, y: chart.y, [this.axis]: coordinate }) : Option.none())),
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
                    const nearest = least(
                        ahead,
                        Order.mapInput(Order.Tuple([Number.Order, Number.Order]), (stop) => [Math.abs(stop[moveAxis] - from[moveAxis]), Math.hypot(stop.x - from.x, stop.y - from.y)] as const),
                    );
                    const same = Option.flatMap(nearest, ({ points }) => Array.findFirst(points, ({ group }) => !isCrossAxis && group === from.points[0]?.group));
                    return Option.orElse(
                        Option.map(same, (point) => this.#read(point)),
                        () => nearest,
                    );
                },
            });
        const neighbor = Option.flatMap(current, ({ points: [from] }) => Array.findFirst(this.#points, (point) => Predicate.hasProperty(from, 'steps') && Predicate.hasProperty(from.steps, key) && point.key === from.steps[key]));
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
        const [first, last] = Option.match(this.#scale(axis), { onNone: () => [], onSome: ({ domain, map }) => [domain[0], domain.at(-1)].map(map) });
        const read = new Set<unknown>(reading.points.map(({ datum }) => datum));
        const sides = SceneSeries.leavesOf(nodes).flatMap((leaf) => (leaf.kind === 'rect' && SceneSeries.ownersOf(leaf).some(({ datum }) => read.has(datum)) ? [leaf[axis], leaf[axis] + leaf[length]] : []));
        const start = chart[axis];
        const end = start + chart[length];
        const rises = Order.isLessThanOrEqualTo(Number.Order)(first ?? 0, last ?? 0);
        const edge = (rises ? Number.ReducerMax : Number.ReducerMin).combineAll([reading[axis], ...sides]);
        return { ...chart, [axis]: rises ? edge : start, [length]: rises ? end - edge : edge - start };
    }

    interval(axes: typeof Axes.Type, ends: Record.ReadonlyRecord<'x' | 'y', readonly [number, number]>): typeof Interval.Type {
        const range = (axis: 'x' | 'y') => (axes.includes(axis) ? Option.flatMap(this.#scale(axis), (scale) => Option.all([valueAt(scale, ends[axis][0]), valueAt(scale, ends[axis][1])])) : Option.none());
        return Record.getSomes({ x: range('x'), y: range('y') });
    }

    brush(axes: typeof Axes.Type, committed: typeof Interval.Type, drag: { readonly from: typeof Position.Type; readonly to: typeof Position.Type; readonly grip: number } | null): Record.ReadonlyRecord<'x' | 'y', readonly [number, number]> {
        const { chart, scales } = this.scene;
        const rangeOf = (axis: 'x' | 'y', length: number): readonly [number, number] => {
            const whole = [chart[axis], chart[axis] + length] as const;
            const clamp = Number.clamp({ minimum: whole[0], maximum: whole[1] });
            const scale = scales[axis];
            const half = (scale?.bandwidth ?? 0) / 2;
            const [first, last] = committed[axis]?.map((value) => clamp(scale?.map(value) ?? 0)).toSorted(Number.Order) ?? [];
            const selected = first === undefined || last === undefined ? undefined : ([first - half, last + half] as const);
            const [start = whole[0], end = whole[1]] = drag === null ? [] : resizeInterval(selected, drag.from[axis], drag.to[axis], drag.grip).map(clamp).toSorted(Number.Order);
            return drag === null || !axes.includes(axis) ? (selected ?? whole) : [start, end];
        };
        return { x: rangeOf('x', chart.width), y: rangeOf('y', chart.height) };
    }

    #read(point: ChartPoint<D, X, Y>): Reading<D, X, Y> {
        return { value: point[`${this.axis}Value`], points: this.#strategy.group(this.#alike(point), { point }), x: point.x, y: point.y };
    }

    #inPlot(position: number): boolean {
        const { chart } = this.scene;
        return Number.between(position, { minimum: Math.floor(chart[this.axis]), maximum: Math.ceil(chart[this.axis] + (this.axis === 'x' ? chart.width : chart.height)) });
    }

    get #empty(): readonly Reading<D, X, Y>[] {
        const { chart } = this.scene;
        this.#gaps ??= this.#supplied().flatMap((value) => {
            const coordinate = this.#coordinateOf(value);
            return this.#inPlot(coordinate) ? [{ value, points: [], x: chart.x, y: chart.y, [this.axis]: coordinate }] : [];
        });
        return this.#gaps;
    }

    #scale(axis: 'x' | 'y'): Option.Option<ResolvedScale> {
        return Record.get(this.scene.scales, axis).pipe(Option.filter(({ type }) => type !== 'none'));
    }

    #coordinateOf(value: ChartValue): number {
        return Option.match(this.#scale(this.axis), { onNone: () => Number.Number.NaN, onSome: ({ map }) => map(value) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const least = <A>(items: readonly A[], order: Order.Order<A>): Option.Option<A> => Array.match(items, { onEmpty: Option.none, onNonEmpty: (candidates) => Option.some(Array.min(candidates, order)) });

const keyOf = (value: ChartValue) => (Predicate.isDate(value) ? value.getTime() : value);

const resizeInterval = (selected: readonly [number, number] | undefined, from: number, to: number, grip: number): readonly number[] => {
    const isInside = ([low, high]: readonly [number, number]) => from > low && from < high;
    const isHeld = (edge: number, range: readonly [number, number]) => Math.abs(from - edge) <= (isInside(range) ? Math.min(grip, (range[1] - range[0]) / 3) : grip);
    return Match.value(selected).pipe(
        Match.when(Match.undefined, () => [from, to]),
        Match.when(
            (range) => isHeld(range[0], range),
            ([, high]) => [to, high],
        ),
        Match.when(
            (range) => isHeld(range[1], range),
            ([low]) => [low, to],
        ),
        Match.when(isInside, ([low, high]) => [low + to - from, high + to - from]),
        Match.orElse(() => [from, to]),
    );
};

const valueAt = (scale: ResolvedScale, position: number): Option.Option<ChartValue> =>
    scale.invert === undefined
        ? Option.map(Option.liftPredicate(scale.domain, Array.isReadonlyArrayNonEmpty), (domain) =>
              Array.min(
                  domain,
                  Order.mapInput(Number.Order, (value: ChartValue) => Math.abs(scale.map(value) - position)),
              ),
          )
        : Option.some(scale.invert(position));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartInspection };
