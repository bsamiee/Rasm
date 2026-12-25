import { Effect, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class RubberBand extends Schema.Class<RubberBand, { readonly brand: unique symbol }>('RubberBand')({ resistance: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.withConstructorDefault(Effect.succeed(0.075))) }) {
    offset(overscroll: number, extent: number): number {
        const pulled = this.resistance * overscroll;
        return extent > 0 ? pulled / (1 + Math.abs(pulled) / extent) : 0;
    }

    overscroll(offset: number, extent: number): number {
        const share = Math.min(Math.abs(offset) / extent, 1 - globalThis.Number.EPSILON);
        return extent > 0 ? (Math.sign(offset) * share * extent) / (this.resistance * (1 - share)) : 0;
    }

    derivative(overscroll: number, extent: number): number {
        return extent > 0 ? this.resistance / (1 + (this.resistance * Math.abs(overscroll)) / extent) ** 2 : 0;
    }

    within(proposed: number, { minimum = -Infinity, maximum = Infinity }: { readonly minimum?: number; readonly maximum?: number }, extent: number): { readonly value: number; readonly derivative: number } {
        const inside = Number.clamp(proposed, { minimum, maximum });
        const beyond = proposed - inside;
        return beyond === 0 ? { value: inside, derivative: 1 } : { value: inside + this.offset(beyond, extent), derivative: this.derivative(beyond, extent) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RubberBand };
