import { Duration, Effect, Schema } from 'effect';
import { calcGeneratorDuration, generateLinearEasing, type KeyframeGenerator, maxGeneratorDuration, spring, type SpringOptions } from 'motion-dom';
import { cubicBezier } from 'motion-utils';

// --- [VALUES] --------------------------------------------------------------------------

const REST = 0.005;

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Progress = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Length = Schema.makeIsBetween({ order: Duration.Order });

const Curve = Schema.TaggedUnion({
    Spring: { visualDuration: Schema.Duration.check(Length({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })), bounce: Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1, exclusiveMinimum: true, exclusiveMaximum: true })) },
    Physical: { stiffness: Positive, damping: Positive, mass: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))) },
    Bezier: { duration: Schema.Duration.check(Length({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true })), points: Schema.Tuple([Progress, Schema.Finite, Progress, Schema.Finite]) },
});

class Transition extends Schema.Class<Transition, { readonly brand: unique symbol }>('Transition')({ curve: Curve }) {
    static readonly spring = (visualDuration: Duration.Input, bounce = 0): Transition => Transition.make({ curve: { _tag: 'Spring', visualDuration: Duration.fromInputUnsafe(visualDuration), bounce } });

    static readonly bezier = (duration: Duration.Input, points: (typeof Curve.cases.Bezier.Type)['points']): Transition => Transition.make({ curve: { _tag: 'Bezier', duration: Duration.fromInputUnsafe(duration), points } });

    static get instant(): Transition {
        return Transition.bezier(Duration.zero, [0, 0, 1, 1]);
    }

    between(from: number, to: number, velocity = 0): (elapsed: Duration.Input) => { readonly value: number; readonly velocity: number; readonly settled: boolean } {
        const generator = this.#generator(from, to, velocity);
        return (elapsed) => {
            const millis = Duration.toMillis(elapsed);
            const { value, done } = generator.next(millis);
            return { value, velocity: done ? 0 : (generator.velocity?.(millis) ?? 0), settled: done };
        };
    }

    timing(velocity = 0): { readonly duration: number; readonly easing: string } {
        const generator = this.#generator(0, 1, velocity);
        const duration = generator.calculatedDuration ?? Math.min(calcGeneratorDuration(generator, 1), maxGeneratorDuration);
        return { duration, easing: Curve.guards.Bezier(this.curve) ? `cubic-bezier(${this.curve.points.join(', ')})` : generateLinearEasing((progress) => generator.next(progress * duration).value, duration) };
    }

    #generator(from: number, to: number, velocity: number): KeyframeGenerator<number> {
        const vibrating = (frequency: number, options: SpringOptions) => {
            const restDelta = (Math.abs(to - from) + Math.abs(velocity) / frequency) * REST;
            return spring({ ...options, keyframes: [from, to], velocity, restDelta, restSpeed: restDelta * frequency });
        };
        return Curve.match(this.curve, {
            Spring: ({ visualDuration, bounce }) => vibrating((2 * Math.PI) / Duration.toSeconds(visualDuration), { visualDuration: Duration.toSeconds(visualDuration), bounce }),
            Physical: ({ stiffness, damping, mass }) => vibrating(Math.sqrt(stiffness / mass), { stiffness, damping, mass }),
            Bezier: ({ duration, points }) => {
                const end = Duration.toMillis(duration);
                const ease = cubicBezier(...points);
                const value = (elapsed: number) => from + (to - from) * (elapsed < end ? ease(elapsed / end) : 1);
                return { calculatedDuration: end, next: (elapsed: number) => ({ value: value(elapsed), done: elapsed >= end }), velocity: (elapsed: number) => (value(elapsed + 1) - value(elapsed)) * 1000 };
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transition };
