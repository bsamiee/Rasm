import { Effect, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Limits = Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite) });

class RubberBand extends Schema.Class<RubberBand, { readonly brand: unique symbol }>('RubberBand')({ resistance: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.withConstructorDefault(Effect.succeed(0.075))) }) {
    static readonly Limits = Limits;

    static readonly Bounds = Schema.Struct({ x: Limits, y: Limits });

    static readonly constrain = (value: number, limits: typeof Limits.Type): number => Number.clamp(value, { minimum: -Infinity, maximum: Infinity, ...limits });

    clamp(pull: number, limits: typeof Limits.Type, extent: number): { readonly value: number; readonly derivative: number } {
        const edge = RubberBand.constrain(pull, limits);
        const resistedPull = this.resistance * (pull - edge);
        const falloff = 1 + Math.abs(resistedPull) / extent;
        return pull === edge ? { value: edge, derivative: 1 } : { value: edge + resistedPull / falloff, derivative: this.resistance / falloff ** 2 };
    }

    invert(value: number, limits: typeof Limits.Type, extent: number): number {
        const edge = RubberBand.constrain(value, limits);
        const share = Math.min(Math.abs(value - edge) / extent, 1 - globalThis.Number.EPSILON);
        return value === edge || extent === 0 ? edge : edge + (value - edge) / (this.resistance * (1 - share));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RubberBand };
