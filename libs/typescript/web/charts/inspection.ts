import { focusGroupX, focusGroupY, focusNearestX, focusNearestY } from '@tanstack/charts/focus';
import { findNearestPoint, viewportInteractionPoints } from '@tanstack/charts/scene';
import type { ChartFocusStrategy, ChartPoint, ChartScene, ChartValue, ResolvedScale, StaticChartDefinition } from '@tanstack/charts/types';
import { Array, Equal, Match, Number, Option, Order, Predicate, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const STRATEGIES = { 'nearest-x': focusNearestX, 'nearest-y': focusNearestY, 'group-x': focusGroupX, 'group-y': focusGroupY } as const;

const ENDS: Record.ReadonlyRecord<string, <A>(stops: readonly A[]) => Option.Option<A>> = { Home: Array.head, End: Array.last };

const MOVES: Record.ReadonlyRecord<string, readonly ['x' | 'y', 1 | -1]> = { ArrowLeft: ['x', -1], ArrowRight: ['x', 1], ArrowUp: ['y', -1], ArrowDown: ['y', 1] };

// --- [TYPES] ---------------------------------------------------------------------------

const Value = Schema.Union([Schema.String, Schema.Finite, Schema.Date]);

const Axes = Schema.Literals(['x', 'y', 'xy']);

const Position = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Interval = Schema.Struct({ x: Schema.optionalKey(Schema.Tuple([Value, Value])), y: Schema.optionalKey(Schema.Tuple([Value, Value])) });

const Target = Schema.Struct({ value: Value, key: Schema.optionalKey(Schema.String) });

interface Reading<D, X extends ChartValue, Y extends ChartValue> {
    readonly value: ChartValue;
    readonly points: readonly ChartPoint<D, X, Y>[];
    readonly x: number;
    readonly y: number;
}

class ChartInspection<D, X extends ChartValue, Y extends ChartValue> {
    static readonly Axes = Axes;

    static readonly Position = Position;

    static readonly Interval = Interval;

    static readonly Target = Target;

    static readonly Value = Value;

    readonly axis: 'x' | 'y';

    readonly scene: ChartScene<D, X, Y>;

    readonly #points: readonly ChartPoint<D, X, Y>[];

    readonly #reach: number;

    readonly #strategy: ChartFocusStrategy<D, X, Y>;

    #stops: readonly ChartPoint<D, X, Y>[] | undefined;

    constructor(scene: ChartScene<D, X, Y>, { focus = 'nearest', maxFocusDistance, spatialIndex }: Pick<StaticChartDefinition<D, X, Y>, 'focus' | 'maxFocusDistance' | 'spatialIndex'>, extensions: ReadonlySet<unknown>) {
        this.scene = scene;
        this.axis = focus === 'group-y' || focus === 'nearest-y' ? 'y' : 'x';
        this.#points = focus === false ? [] : viewportInteractionPoints(scene).filter(({ datum }) => !extensions.has(datum));
        const preset = Predicate.isString(focus) ? Record.get<string, ChartFocusStrategy<D, X, Y>>(STRATEGIES, focus) : Option.none();
        this.#reach = maxFocusDistance ?? (Option.isSome(preset) ? Number.Number.POSITIVE_INFINITY : 48);
        const index = spatialIndex?.(this.#points, { scene });
        const nearest: ChartFocusStrategy<D, X, Y> = { resolve: (_points, { x, y, maxDistance }) => Array.fromNullishOr(index === undefined ? findNearestPoint(scene, x, y, maxDistance, this.#points) : index.findNearest(x, y, maxDistance)), group: (_points, { point }) => [point], navigation: (points) => points };
        this.#strategy = typeof focus === 'object' ? focus : Option.getOrElse(preset, () => nearest);
    }

    get stops(): readonly ChartPoint<D, X, Y>[] {
        this.#stops ??= Array.sort(
            this.#strategy.navigation(this.#points),
            Order.mapInput(Number.Order, (point: ChartPoint<D, X, Y>) => point[this.axis]),
        );
        return this.#stops;
    }

    read(point: ChartPoint<D, X, Y>): Reading<D, X, Y> {
        return { value: point[`${this.axis}Value`], points: this.#strategy.group(this.#points, { point }), x: point.x, y: point.y };
    }

    at(position: typeof Position.Type): Option.Option<Reading<D, X, Y>> {
        const points = this.#strategy.resolve(this.#points, { ...position, maxDistance: this.#reach });
        const slot = Option.flatMap(this.#scale(this.axis), (scale) => (scale.invert === undefined ? Option.map(valueAt(scale, position[this.axis]), (value) => ({ value, middle: scale.map(value) })) : Option.none()));
        return Option.match(slot, {
            onNone: () => Option.map(Array.head(points), (point) => ({ ...this.read(point), points })),
            onSome: ({ value, middle }) => {
                const within = points.filter((point) => Equal.equals(point[`${this.axis}Value`], value));
                return Option.some({ value, points: within, x: within[0]?.x ?? middle, y: within[0]?.y ?? middle, ...(within.length === 0 && { [this.axis === 'x' ? 'y' : 'x']: this.scene.chart[this.axis === 'x' ? 'y' : 'x'] }) });
            },
        });
    }

    locate({ value, key }: typeof Target.Type): Option.Option<Reading<D, X, Y>> {
        const { chart } = this.scene;
        const field = `${this.axis}Value` as const;
        return Array.findFirst(this.#points, (point) => point.key === key).pipe(
            Option.map((point) => this.read(point)),
            Option.orElse(() => Option.flatMap(this.#scale(this.axis), (scale) => this.at({ x: chart.x, y: chart.y, [this.axis]: scale.map(value) }))),
            Option.orElse(() =>
                Option.map(
                    Array.findFirst(this.#points, (point) => Equal.equals(point[field], value)),
                    (point) => this.read(point),
                ),
            ),
        );
    }

    step(current: Option.Option<ChartPoint<D, X, Y>>, key: string): Option.Option<ChartPoint<D, X, Y>> {
        const { stops } = this;
        const nearest = (points: readonly ChartPoint<D, X, Y>[], from: ChartPoint<D, X, Y>, along: 'x' | 'y') =>
            Option.map(Option.liftPredicate(points, Array.isReadonlyArrayNonEmpty), (some) =>
                Array.min(
                    some,
                    Order.mapInput(Order.Tuple([Number.Order, Number.Order]), (point: ChartPoint<D, X, Y>) => [Math.abs(point[along] - from[along]), Math.hypot(point.x - from.x, point.y - from.y)] as const),
                ),
            );
        const move = ([along, sign]: readonly ['x' | 'y', 1 | -1]) =>
            Option.match(current, {
                onNone: () => (sign > 0 ? Array.head(stops) : Array.last(stops)),
                onSome: (from) => {
                    const group = this.#strategy.group(this.#points, { point: from });
                    const ahead = (along === this.axis || group.length === 1 ? stops : group).filter((point) => sign * (point[along] - from[along]) > 0);
                    return Option.map(nearest(ahead, from, along), (found) => (along === this.axis ? this.#strategy.group(this.#points, { point: found }).find((point) => point.group === from.group) : undefined) ?? found);
                },
            });
        return Record.get(ENDS, key).pipe(
            Option.flatMap((end) => end(stops)),
            Option.orElse(() => Option.flatMap(Record.get(MOVES, key), move)),
        );
    }

    interval(axes: typeof Axes.Type, ends: Record.ReadonlyRecord<'x' | 'y', readonly [number, number]>): typeof Interval.Type {
        const range = (axis: 'x' | 'y') => (axes.includes(axis) ? Option.flatMap(this.#scale(axis), (scale) => Option.all([valueAt(scale, ends[axis][0]), valueAt(scale, ends[axis][1])])) : Option.none());
        return Record.getSomes({ x: range('x'), y: range('y') });
    }

    brush(axes: typeof Axes.Type, committed: typeof Interval.Type, drag: { readonly from: typeof Position.Type; readonly to: typeof Position.Type } | null, grip = 8): Record.ReadonlyRecord<'x' | 'y', readonly [number, number]> {
        const { chart, scales } = this.scene;
        const along = (axis: 'x' | 'y', length: number): readonly [number, number] => {
            const whole = [chart[axis], chart[axis] + length] as const;
            const clamp = Number.clamp({ minimum: whole[0], maximum: whole[1] });
            const scale = scales[axis];
            const half = (scale?.bandwidth ?? 0) / 2;
            const [first, last] = committed[axis]?.map((value) => clamp(scale?.map(value) ?? 0)).toSorted(Number.Order) ?? [];
            const held = first === undefined || last === undefined ? undefined : ([first - half, last + half] as const);
            const [start = whole[0], end = whole[1]] = drag === null ? [] : stretched(held, drag.from[axis], drag.to[axis], grip).map(clamp).toSorted(Number.Order);
            return drag === null || !axes.includes(axis) ? (held ?? whole) : [start, end];
        };
        return { x: along('x', chart.width), y: along('y', chart.height) };
    }

    #scale(axis: 'x' | 'y'): Option.Option<ResolvedScale> {
        return Record.get(this.scene.scales, axis);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stretched = (held: readonly [number, number] | undefined, from: number, to: number, grip: number): readonly number[] =>
    Match.value(held).pipe(
        Match.when(Match.undefined, () => [from, to]),
        Match.when(
            ([low]) => Math.abs(from - low) <= grip,
            ([, high]) => [to, high],
        ),
        Match.when(
            ([, high]) => Math.abs(from - high) <= grip,
            ([low]) => [low, to],
        ),
        Match.when(
            ([low, high]) => from > low && from < high,
            ([low, high]) => [low + to - from, high + to - from],
        ),
        Match.orElse(() => [from, to]),
    );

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
