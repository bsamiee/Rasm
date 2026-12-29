import { Duration, Effect, Function, Schema } from 'effect';
import { calcGeneratorDuration, cubicBezierAsString, generateLinearEasing, getSpringOptions, maxGeneratorDuration, spring, type SpringOptions } from 'motion-dom';
import { cubicBezier, velocityPerSecond } from 'motion-utils';

// --- [VALUES] --------------------------------------------------------------------------

const REST = 0.005;

const PRECISE = { restDelta: Number.EPSILON, restSpeed: Number.EPSILON };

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

    get decay(): number {
        return responseOf(this.curve).decay;
    }

    between(from: number, to: number, velocity = 0): (elapsed: Duration.Input) => { readonly value: number; readonly velocity: number; readonly settled: boolean } {
        const { sample } = responseOf(this.curve);
        return (elapsed) => {
            const { distance, speed, settled } = sample(Duration.toMillis(elapsed), to - from, velocity);
            return settled ? { value: to, velocity: 0, settled } : { value: from + distance, velocity: speed, settled };
        };
    }

    timing(velocity = 0): { readonly duration: number; readonly easing: string } {
        const sample = this.between(0, 1, velocity);
        const next = (elapsed: number) => {
            const { value, settled } = sample(elapsed);
            return { value, done: settled };
        };
        const duration = Curve.guards.Bezier(this.curve) ? Duration.toMillis(this.curve.duration) : Math.min(calcGeneratorDuration({ calculatedDuration: null, next }, 1), maxGeneratorDuration);
        return { duration, easing: Curve.guards.Bezier(this.curve) ? cubicBezierAsString(this.curve.points) : generateLinearEasing((progress) => sample(progress * duration).value, duration) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const responseOf = Function.memoize((curve: typeof Curve.Type) => {
    const makeSpring = (options: SpringOptions, frequency: number) => {
        const { damping, mass } = getSpringOptions(options);
        const step = spring({ ...options, ...PRECISE, keyframes: [0, 1] });
        const impulse = spring({ ...options, ...PRECISE, keyframes: [0, 0], velocity: 1 });
        const sample = (millis: number, span: number, velocity: number) => {
            const distance = span * step.next(millis).value + velocity * impulse.next(millis).value;
            const speed = span * (step.velocity?.(millis) ?? 0) + velocity * (impulse.velocity?.(millis) ?? 0);
            const rest = (Math.abs(span) + Math.abs(velocity) / frequency) * REST;
            return { distance, speed, settled: Math.abs(span - distance) <= rest && Math.abs(speed) <= rest * frequency };
        };
        return { sample, decay: damping / (2 * mass) };
    };
    return Curve.match(curve, {
        Spring: ({ visualDuration, bounce }) => {
            const seconds = Duration.toSeconds(visualDuration);
            return makeSpring({ visualDuration: seconds, bounce }, (2 * Math.PI) / seconds);
        },
        Physical: ({ _tag, ...options }) => makeSpring(options, Math.sqrt(options.stiffness / options.mass)),
        Bezier: ({ duration, points }) => {
            const end = Duration.toMillis(duration);
            const ease = cubicBezier(...points);
            const share = (millis: number) => (millis < end ? ease(millis / end) : 1);
            return { sample: (millis: number, span: number) => ({ distance: span * share(millis), speed: velocityPerSecond(span * (share(millis + 1) - share(millis)), 1), settled: millis >= end }), decay: 0 };
        },
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transition };
