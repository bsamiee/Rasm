import type { Point } from '@rasm/web-interaction/point';
import { Array, Duration, Effect, Number, Record, Schema } from 'effect';
import { memo, progress } from 'motion-utils';

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Exponent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(2));

class Momentum extends Schema.Class<Momentum, { readonly brand: unique symbol }>('Momentum')({
    velocity: Schema.Finite,
    exponent: Exponent.pipe(Schema.withConstructorDefault(Effect.succeed(4))),
    deceleration: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1000))),
    maximumDuration: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.seconds(2)))),
    minimumDuration: Schema.Duration.pipe(Schema.withConstructorDefault(Effect.succeed(Duration.zero))),
    targetDistance: Schema.optionalKey(Schema.Finite),
}) {
    static readonly Options = Schema.Struct({ exponent: Schema.optionalKey(Exponent), deceleration: Schema.optionalKey(Positive), maximumDuration: Schema.optionalKey(Schema.Duration) });

    static project(offset: Point, velocity: Point, { destination, minimumDuration = Duration.zero, ...options }: typeof Momentum.Options.Type & { readonly destination: (landing: Point) => Point; readonly minimumDuration?: Duration.Duration }) {
        const landing = Record.map(offset, (value, axis) => value + Momentum.make({ ...options, velocity: velocity[axis] }).distance);
        const target = destination(landing);
        const axes = Record.map(offset, (value, axis) => Momentum.make({ ...options, velocity: velocity[axis], minimumDuration, targetDistance: target[axis] - value }));
        return { target, axes, duration: Duration.max(axes.x.duration, axes.y.duration) };
    }

    get duration(): Duration.Duration {
        const { velocity, deceleration, targetDistance = velocity } = this;
        const freeDuration = this.targetDistance === undefined ? Math.abs(velocity) / deceleration : (this.exponent * targetDistance) / velocity;
        const duration = targetDistance * velocity > 0 ? freeDuration : 0;
        return Duration.max(this.minimumDuration, Duration.min(this.maximumDuration, Duration.seconds(duration)));
    }

    get distance(): number {
        return this.targetDistance ?? (this.velocity * Duration.toSeconds(this.duration)) / this.exponent;
    }

    offsets(over: Duration.Input = this.duration, precision = 0.5): readonly number[] {
        const { total, bend, sample } = this.#curve();
        const span = Duration.toSeconds(over);
        const steps = total === 0 ? 1 : Math.max(1, Math.ceil((Math.sqrt(bend / (8 * precision)) * span) / total));
        return Array.makeBy(steps + 1, (step) => sample((span * step) / steps).offset);
    }

    sample(elapsed: Duration.Input): { readonly offset: number; readonly velocity: number; readonly settled: boolean } {
        return this.#curve().sample(Duration.toSeconds(elapsed));
    }

    readonly #curve = memo(() => {
        const total = Duration.toSeconds(this.duration);
        const { velocity, exponent, distance } = this;
        const surplus = velocity * total - exponent * distance;
        const bend = exponent * ((exponent - 1) * Math.abs(distance) + 2 * Math.abs(surplus));
        const sample = (elapsed: number) => {
            const share = Number.clamp(progress(0, total, elapsed), { minimum: 0, maximum: 1 });
            const left = 1 - share;
            const tail = left ** exponent;
            const offset = distance * (1 - tail) + surplus * share * tail;
            const speed = (velocity * total - (exponent + 1) * surplus * share) * left ** (exponent - 1);
            return { offset, velocity: share === 1 ? 0 : speed / total, settled: share === 1 };
        };
        return { total, bend, sample };
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Momentum };
