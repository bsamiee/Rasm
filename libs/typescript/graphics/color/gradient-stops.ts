import { spaces } from 'colorjs.io/fn';
import { zdiv } from 'colorjs.io/src/util.js';
import { bisector } from 'd3-array';
import { Array, Function, Number, Order, Predicate, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Gradient } from '#/gradient';

// --- [TYPES] ---------------------------------------------------------------------------

const Stop = Schema.Struct({ color: Color, position: Color.UnitInterval });

const positions = bisector(({ position }: typeof Stop.Type) => position);

class GradientStops extends Schema.Class<GradientStops, { readonly brand: unique symbol }>('GradientStops')({ stops: Schema.NonEmptyArray(Stop), interpolation: Schema.optionalKey(Color.Interpolation) }) {
    static readonly Stop = Stop;

    static readonly #sorted = Function.memoize(({ stops }: GradientStops) => Array.sortWith(stops, Struct.get('position'), Order.Number));

    static readonly #gradient = Function.memoize((gradient: GradientStops) => {
        const stops = GradientStops.#sorted(gradient);
        const parts = Array.window(stops, 2).map(([from, into]) => {
            const interpolate = Color.interpolate(from.color, into.color, gradient.interpolation);
            return (position: number) => interpolate((position - from.position) / (into.position - from.position));
        });
        return new Gradient({
            pieces: Number.max(parts.length, 1),
            colorAt: (position) => {
                const index = positions.right(stops, position);
                return parts[index - 1]?.(position) ?? (index === 0 ? stops[0] : Array.lastNonEmpty(stops)).color;
            },
        });
    });

    colorAt(position: number): Color {
        return this.toGradient().colorAt(position);
    }

    toSorted(): GradientStops {
        return this.withStops(GradientStops.#sorted(this));
    }

    toGradient(): Gradient {
        return GradientStops.#gradient(this);
    }

    toCss(direction: number | 'to right' | 'to left' | 'to top' | 'to bottom' = 'to right'): string {
        const { space = spaces.OKLab, hue = 'shorter' } = this.interpolation ?? {};
        const method = `in ${space.cssId}${space.isPolar ? ` ${hue} hue` : ''}`;
        const colorStops = GradientStops.#sorted(this).map(({ color, position }) => `${color.toCss()} ${position * 100}%`);
        return `linear-gradient(${Predicate.isString(direction) ? direction : `${direction}deg`} ${method}, ${[...colorStops, ...(colorStops.length === 1 ? colorStops : [])].join(', ')})`;
    }

    // --- [EDITS]

    withStops(stops: readonly (typeof Stop)['Type'][]): GradientStops {
        return Array.match(stops, { onEmpty: () => this, onNonEmpty: (replacement) => GradientStops.make({ ...this, stops: replacement }) });
    }

    insert(position: number): GradientStops {
        return this.withStops([...this.stops, { color: this.colorAt(position), position }]).toSorted();
    }

    remove(index: number): GradientStops {
        return this.withStops(this.stops.filter((_, position) => position !== index));
    }

    distribute(): GradientStops {
        const stops = GradientStops.#sorted(this);
        return this.withStops(stops.map(({ color }, index) => ({ color, position: zdiv(index, stops.length - 1) })));
    }

    widestGapCenter(): number {
        const gaps = Array.window([0, ...GradientStops.#sorted(this).map(Struct.get('position')), 1], 2).map(([start, end]) => ({ width: end - start, center: (start + end) / 2 }));
        return Array.match(gaps, { onEmpty: () => 0.5, onNonEmpty: (candidates) => Array.max(candidates, Order.mapInput(Number.Order, Struct.get('width'))).center });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { GradientStops };
