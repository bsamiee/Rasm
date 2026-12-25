import { Array, Duration, Effect, Number, Option, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FRAMES_PER_SECOND = 60;

// --- [TYPES] ---------------------------------------------------------------------------

class Momentum extends Schema.Class<Momentum, { readonly brand: unique symbol }>('Momentum')({
    velocity: Schema.Finite,
    deceleration: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.withConstructorDefault(Effect.succeed(1000))),
    longest: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.seconds(2)))),
    shortest: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.zero))),
    landing: Schema.optionalKey(Schema.Finite),
}) {
    get duration(): Duration.Duration {
        const { velocity, deceleration, landing = velocity } = this;
        const natural = this.landing === undefined ? Math.abs(velocity) / deceleration : (4 * landing) / velocity;
        const ahead = landing * velocity > 0 ? natural : 0;
        return Duration.max(this.shortest, Duration.min(this.longest, Duration.seconds(ahead)));
    }

    get distance(): number {
        return this.landing ?? (this.velocity * Duration.toSeconds(this.duration)) / 4;
    }

    get offsets(): readonly number[] {
        const steps = Math.ceil(Duration.toSeconds(this.duration) * FRAMES_PER_SECOND);
        return Array.makeBy(steps + 1, (step) => this.at(Duration.times(this.duration, step / Math.max(1, steps))).offset);
    }

    at(elapsed: Duration.Input): { readonly offset: number; readonly velocity: number; readonly settled: boolean } {
        const { distance } = this;
        const total = Duration.toSeconds(this.duration);
        const progress = Number.divide(Duration.toSeconds(elapsed), total).pipe(Option.match({ onNone: () => 1, onSome: Number.clamp({ minimum: 0, maximum: 1 }) }));
        const left = 1 - progress;
        const surplus = this.velocity * total - 4 * distance;
        return { offset: distance * (1 - left ** 4) + surplus * progress * left ** 4, velocity: progress === 1 ? 0 : (4 * distance * left ** 3 + surplus * left ** 3 * (left - 4 * progress)) / total, settled: progress === 1 };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Momentum };
