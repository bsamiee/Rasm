import { Array, Duration, Effect, Number, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

class Momentum extends Schema.Class<Momentum, { readonly brand: unique symbol }>('Momentum')({
    velocity: Schema.Finite,
    deceleration: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1000))),
    maximumDuration: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.seconds(2)))),
    minimumDuration: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.zero))),
    targetDistance: Schema.optionalKey(Schema.Finite),
}) {
    static readonly Options = Schema.Struct({ deceleration: Schema.optionalKey(Positive), maximumDuration: Schema.optionalKey(Schema.Duration) });

    get duration(): Duration.Duration {
        const { velocity, deceleration, targetDistance = velocity } = this;
        const freeDuration = this.targetDistance === undefined ? Math.abs(velocity) / deceleration : (4 * targetDistance) / velocity;
        const duration = targetDistance * velocity > 0 ? freeDuration : 0;
        return Duration.max(this.minimumDuration, Duration.min(this.maximumDuration, Duration.seconds(duration)));
    }

    get distance(): number {
        return this.targetDistance ?? (this.velocity * Duration.toSeconds(this.duration)) / 4;
    }

    offsets(over: Duration.Input = this.duration, precision = 0.5): readonly number[] {
        const { distance } = this;
        const total = Duration.toSeconds(this.duration);
        const span = Duration.toSeconds(over);
        const bend = 12 * Math.abs(distance) + 8 * Math.abs(this.velocity * total - 4 * distance);
        const steps = Math.max(1, total === 0 ? 0 : Math.ceil((Math.sqrt(bend / (8 * precision)) * span) / total));
        return Array.makeBy(steps + 1, (step) => this.sample(Duration.seconds((span * step) / steps)).offset);
    }

    sample(elapsed: Duration.Input): { readonly offset: number; readonly velocity: number; readonly settled: boolean } {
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
