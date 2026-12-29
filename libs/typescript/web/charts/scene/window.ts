import type { ChartContinuousDomain, ChartPoint, ChartPositionScaleOptions, ChartScene, ChartValue, ResolvedScale } from '@tanstack/charts/types';
import { least, pairs } from 'd3-array';
import { Array, Equal, Function, Number, Option, Predicate, Record, Struct } from 'effect';
import type { ChartInspection } from '#/inspection';
import { mapScale } from '#/scene/map-scale';
import { remember } from '#/scene/remember';

// --- [VALUES] --------------------------------------------------------------------------

const EDGE = 0.5;

// --- [TYPES] ---------------------------------------------------------------------------

type Axis = keyof typeof ChartInspection.Position.Type;

type Interval = typeof ChartInspection.Interval.Type;

type Ends = NonNullable<Interval[Axis]>;

class ChartWindow {
    readonly #scene: Pick<ChartScene, 'chart' | 'points' | 'scales'>;

    readonly #spacing = remember((axis: Axis) => 2 * closest(this.#scene.points.map((point) => point[axis])));

    readonly bounds = remember((axis: Axis) => {
        const { chart, scales } = this.#scene;
        const low = chart[axis];
        const high = low + (axis === 'x' ? chart.width : chart.height);
        const scale = scales[axis]?.type === 'none' ? undefined : scales[axis];
        return { whole: [low, high] as const, clamp: Number.clamp({ minimum: low, maximum: high }), scale };
    });

    readonly #axes = remember((axis: Axis) => {
        const { whole, clamp, scale } = this.bounds(axis);
        return Option.map(Option.fromUndefinedOr(scale), (resolved) => projection(resolved, whole, clamp, () => this.#spacing(axis)));
    });

    readonly fit = Function.memoize((window: Interval): Interval => {
        const fitted = this.#mapAxes(window, Struct.keys(window), (axis, scale) => Option.flatMap(Option.fromUndefinedOr(window[axis]), scale.fit));
        return Equal.equals(fitted, window) ? window : fitted;
    });

    constructor(scene: Pick<ChartScene, 'chart' | 'points' | 'scales'>) {
        this.#scene = scene;
    }

    interval(axes: typeof ChartInspection.Axes.Type, ends: Record.ReadonlyRecord<Axis, readonly [number, number]>): Interval {
        return this.#mapAxes({}, axes, (axis, { valueAt }) => Option.all([valueAt(ends[axis][0]), valueAt(ends[axis][1])]));
    }

    move(window: Interval, { origin, delta, factor }: { readonly origin: typeof ChartInspection.Position.Type; readonly delta: typeof ChartInspection.Position.Type; readonly factor: number }, axes: typeof ChartInspection.Axes.Type): Interval {
        return this.#mapAxes(window, axes, (axis, { span, low, high, minimum, values }) => {
            const [start, end] = span(window[axis]);
            const center = start + origin[axis] * (end - start);
            const width = Number.clamp((end - start) / factor, { minimum: Math.min(minimum(), high - low), maximum: high - low });
            const first = Number.clamp(center - width * (origin[axis] + delta[axis]), { minimum: low, maximum: high - width });
            return values(first, first + width, Math.sign(1 - factor), factor === 1 ? undefined : center);
        });
    }

    reveal(window: Interval, point: Pick<ChartPoint, Axis>): Interval {
        return this.#mapAxes(window, 'xy', (axis, { span, half, values }) => {
            const [start, end] = span(window[axis]);
            const first = Number.clamp(start, { minimum: point[axis] + half - (end - start), maximum: point[axis] - half });
            return first === start ? Option.fromUndefinedOr(window[axis]) : values(first, first + end - start, 0);
        });
    }

    room(window: Interval, axes: typeof ChartInspection.Axes.Type) {
        const room = (axis: Axis) =>
            Option.match(axes.includes(axis) ? this.#axes(axis) : Option.none(), {
                onNone: () => ({ minimum: 0, maximum: 0 }),
                onSome: ({ span, low, high }) => {
                    const [start, end] = span(window[axis]);
                    const zoom = end === start ? 0 : (high - low) / (end - start);
                    return { minimum: (end - high) * zoom, maximum: (start - low) * zoom };
                },
            });
        return { x: room('x'), y: room('y') };
    }

    over(scales: Readonly<Record<string, ChartPositionScaleOptions | null>>, window: Interval): Readonly<Record<string, ChartPositionScaleOptions | null>> {
        return Record.map(scales, (options, id) => {
            const interval = window[options?.channel ?? (id === 'y' ? 'y' : 'x')];
            const scale = this.#scene.scales[id];
            const visible = (source: ChartPositionScaleOptions, ends: Ends, resolved: ResolvedScale) => (resolved.invert !== undefined && isContinuous(ends) ? { ...source, viewport: { ...source.viewport, domain: ends } } : stretchCategories(source, resolved.domain, ends));
            return options === null || interval === undefined || scale === undefined ? options : visible(options, interval, scale);
        });
    }

    #mapAxes(window: Interval, axes: typeof ChartInspection.Axes.Type | readonly Axis[], change: (axis: Axis, scale: ReturnType<typeof projection>) => Option.Option<Ends>): Interval {
        const next = (axis: Axis) => Option.match(axes.includes(axis) ? this.#axes(axis) : Option.none(), { onNone: () => Option.fromUndefinedOr(window[axis]), onSome: (scale) => change(axis, scale) });
        return Record.getSomes({ x: next('x'), y: next('y') });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const projection = ({ domain, map, invert }: ResolvedScale, [low, high]: readonly [number, number], clamp: (position: number) => number, spacing: () => number) => {
    const places = Array.sortWith(domain, (value) => map(value), Number.Order);
    const ascends = Equal.equals(places[0], domain[0]);
    const interval = (from: ChartValue | undefined, to: ChartValue | undefined): Option.Option<Ends> => (from === undefined || to === undefined ? Option.none() : Option.some(ascends ? [from, to] : [to, from]));
    const step = invert === undefined ? Math.min(closest(domain.map(map)), high - low) : 0;
    const half = step / 2;
    const span = (window: Ends | undefined): readonly [number, number] => {
        const [first, last] = window?.map(map) ?? [];
        return first !== undefined && last !== undefined && globalThis.Number.isFinite(first) && globalThis.Number.isFinite(last) ? [clamp(Math.min(first, last) - half), clamp(Math.max(first, last) + half)] : [low, high];
    };
    const valueAt = (position: number) => Option.fromUndefinedOr(invert?.(position) ?? least(domain, (value: ChartValue) => Math.abs(map(value) - position)));
    const common = { low, high, span, half, valueAt };
    return invert === undefined
        ? {
              ...common,
              minimum: () => step,
              fit: ([from, to]: Ends): Option.Option<Ends> => {
                  const known = (value: ChartValue) => domain.some((entry) => Equal.equals(entry, value));
                  const start = known(from);
                  const end = known(to);
                  return start || end ? Option.all([Option.fromUndefinedOr(start ? from : domain[0]), Option.fromUndefinedOr(end ? to : domain.at(-1))]) : Option.none();
              },
              values: (first: number, last: number, trend: number, center = (first + last) / 2) => {
                  const share = (last - first) / step;
                  const count = Number.clamp(trend === 0 ? Math.round(share) : trend * Math.ceil(trend * share - 0.01), { minimum: 1, maximum: places.length });
                  const anchor = Number.clamp(Math.floor((center - low) / step), { minimum: 0, maximum: places.length - 1 });
                  const nearest = Number.clamp(Math.round(((first + last) / 2 - low) / step - count / 2), { minimum: 0, maximum: places.length - count });
                  const start = Number.clamp(nearest, { minimum: anchor - count + 1, maximum: anchor });
                  return count >= places.length ? Option.none<Ends>() : interval(places[start], places[start + count - 1]);
              },
          }
        : {
              ...common,
              minimum: spacing,
              fit: ([from, to]: Ends): Option.Option<Ends> => {
                  const edge = (value: ChartValue) => {
                      const position = map(value);
                      const clipped = clamp(position);
                      return { position, clipped, past: Math.abs(position - clipped) > EDGE };
                  };
                  const a = edge(from);
                  const b = edge(to);
                  const lost = !globalThis.Number.isFinite(a.position) || !globalThis.Number.isFinite(b.position) || ((a.past || b.past) && Math.abs(a.clipped - b.clipped) < spacing());
                  return lost ? Option.none() : Option.some([a.past ? invert(a.clipped) : from, b.past ? invert(b.clipped) : to]);
              },
              values: (first: number, last: number) => (last - first >= high - low ? Option.none<Ends>() : interval(invert(first), invert(last))),
          };
};

const isContinuous = (interval: Ends): interval is ChartContinuousDomain => interval.every(Predicate.isNumber) || interval.every(Predicate.isDate);

const closest = (positions: readonly number[]): number => {
    const ordered = Array.sort([...new Set(positions)], Number.Order);
    return Number.ReducerMin.combineAll(pairs(ordered, (one, next) => next - one));
};

const stretchCategories = (source: ChartPositionScaleOptions, domain: readonly ChartValue[], interval: Ends): ChartPositionScaleOptions => {
    const { scale, axis = {}, ...options } = source;
    const ends = interval.map((value) => domain.findIndex((entry) => Equal.equals(entry, value)));
    const first = Number.ReducerMin.combineAll(ends);
    const last = Number.ReducerMax.combineAll(ends);
    const visible = domain.slice(first, last + 1);
    const { ticks = {} } = axis === false ? {} : axis;
    const values = ticks === false ? visible : (ticks.values?.filter((value) => visible.some((entry) => Equal.equals(entry, value))) ?? visible);
    return first < 0
        ? source
        : {
              ...options,
              axis: axis === false ? false : { ...axis, ticks: ticks === false ? false : { ...Struct.omit(ticks, ['count', 'spacing']), values } },
              scale: mapScale(scale, (instance) => {
                  const { range } = instance;
                  return Object.assign(instance, {
                      range: (span?: Iterable<number>) => {
                          const [from = 0, to = 0] = span ?? [];
                          const length = (to - from) / visible.length;
                          return span === undefined ? range() : range([from - first * length, from + (instance.domain().length - first) * length]);
                      },
                  });
              }),
          };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChartWindow };
