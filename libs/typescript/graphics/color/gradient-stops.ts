import { Array, Number, Option, Order, Predicate, Schema, Struct } from 'effect';
import { Color } from '#/color';
import { Gradient } from '#/gradient';

// --- [TYPES] ---------------------------------------------------------------------------

const Stop = Schema.Struct({ color: Color, position: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) });

const Direction = Schema.Union([Schema.Finite, Schema.Literals(['to right', 'to left', 'to top', 'to bottom'])]);

class GradientStops extends Schema.Class<GradientStops, { readonly brand: unique symbol }>('GradientStops')({ stops: Schema.NonEmptyArray(Stop), interpolation: Schema.optionalKey(Color.Interpolation) }) {
    static readonly Stop = Stop;

    at(position: number): Color {
        const [preceding, following] = Array.span(this.toSorted().stops, (stop) => stop.position <= position);
        const start = preceding.at(-1) ?? following[0] ?? Array.headNonEmpty(this.stops);
        const end = following[0] ?? start;
        return start === end ? start.color : Color.between(start.color, end.color, this.interpolation)((position - start.position) / (end.position - start.position));
    }

    toSorted(): GradientStops {
        return this.withStops(Array.sortWith(this.stops, Struct.get('position'), Order.Number));
    }

    toGradient(): Gradient {
        return new Gradient({ at: (position) => this.at(position), pieces: Number.max(this.stops.length - 1, 1) });
    }

    toCss(direction: typeof Direction.Type = 'to right'): string {
        const { space, hue = 'shorter' } = this.interpolation ?? {};
        const method = space === undefined ? 'in oklab' : `in ${space.cssId}${space.isPolar ? ` ${hue} hue` : ''}`;
        const colorStops = this.toSorted().stops.map(({ color, position }) => `${color.toCss()} ${position * 100}%`);
        return `linear-gradient(${Predicate.isString(direction) ? direction : `${direction}deg`} ${method}, ${[...colorStops, ...(colorStops.length === 1 ? colorStops : [])].join(', ')})`;
    }

    // --- [EDITS]

    withStops(stops: readonly (typeof Stop)['Type'][]): GradientStops {
        return Array.match(stops, { onEmpty: () => this, onNonEmpty: (replacement) => GradientStops.make({ ...this, stops: replacement }) });
    }

    insert(position: number): GradientStops {
        return this.withStops([...this.stops, { color: this.at(position), position }]).toSorted();
    }

    remove(index: number): GradientStops {
        return this.withStops(this.stops.filter((_, position) => position !== index));
    }

    distribute(): GradientStops {
        const { stops } = this.toSorted();
        return this.withStops(stops.map(({ color }, index) => ({ color, position: Option.getOrElse(Number.divide(index, stops.length - 1), () => 0) })));
    }

    widestGapCenter(): number {
        const positions = [0, ...this.toSorted().stops.map(Struct.get('position')), 1];
        const gaps = Array.zip(positions, positions.slice(1)).map(([start, end]) => ({ width: end - start, center: (start + end) / 2 }));
        return Array.match(gaps, { onEmpty: () => 0.5, onNonEmpty: (candidates) => Array.max(candidates, Order.mapInput(Number.Order, Struct.get('width'))).center });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { GradientStops };
