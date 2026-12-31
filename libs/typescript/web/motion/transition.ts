import { Duration, Effect, Function, Schema, Struct } from 'effect';
import { calcGeneratorDuration, cubicBezierAsString, generateLinearEasing, getSpringOptions, interpolate, maxGeneratorDuration, spring, type SpringOptions, supportedWaapiEasing } from 'motion-dom';
import { type Easing, easingDefinitionToFunction, velocityPerSecond } from 'motion-utils';

// --- [VALUES] --------------------------------------------------------------------------

const REST = 0.005;

const PRECISE = { restDelta: Number.EPSILON, restSpeed: Number.EPSILON };

// --- [TYPES] ---------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Progress = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Length = Schema.makeIsBetween({ order: Duration.Order });

const Span = Schema.Duration.check(Length({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true }));

const Curve = Schema.TaggedUnion({
    Spring: { visualDuration: Schema.Duration.check(Length({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMinimum: true, exclusiveMaximum: true })), bounce: Schema.Finite.check(Schema.isBetween({ minimum: -1, maximum: 1, exclusiveMinimum: true, exclusiveMaximum: true })) },
    Physical: { stiffness: Positive, damping: Positive, mass: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))) },
    Bezier: { duration: Span, points: Schema.Tuple([Progress, Schema.Finite, Progress, Schema.Finite]) },
    Ease: { duration: Span, name: Schema.Literals(['linear', 'ease', 'easeIn', 'easeOut', 'easeInOut']) },
    Linear: { duration: Span, stops: Schema.Array(Schema.Struct({ offset: Progress, value: Schema.Finite })).check(Schema.makeFilter((stops) => stops.every(({ offset }, index) => offset >= (stops[index - 1]?.offset ?? 0)) || 'stops in order of increasing offset')) },
});

class Transition extends Schema.Class<Transition, { readonly brand: unique symbol }>('Transition')({ curve: Curve }) {
    static readonly spring = (visualDuration: Duration.Input, bounce = 0): Transition => Transition.make({ curve: { _tag: 'Spring', visualDuration: Duration.fromInputUnsafe(visualDuration), bounce } });

    static readonly bezier = (duration: Duration.Input, points: (typeof Curve.cases.Bezier.Type)['points']): Transition => Transition.make({ curve: { _tag: 'Bezier', duration: Duration.fromInputUnsafe(duration), points } });

    static readonly ease = (duration: Duration.Input, name: (typeof Curve.cases.Ease.Type)['name'] = 'ease'): Transition => Transition.make({ curve: { _tag: 'Ease', duration: Duration.fromInputUnsafe(duration), name } });

    static readonly linear = (duration: Duration.Input, stops: (typeof Curve.cases.Linear.Type)['stops']): Transition => Transition.make({ curve: { _tag: 'Linear', duration: Duration.fromInputUnsafe(duration), stops } });

    static get instant(): Transition {
        return Transition.ease(Duration.zero, 'linear');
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
        return responseOf(this.curve).timing ?? springTiming(this.between(0, 1, velocity));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const springTiming = (sample: ReturnType<Transition['between']>) => {
    const next = (elapsed: number) => {
        const { value, settled } = sample(elapsed);
        return { value, done: settled };
    };
    const duration = Math.min(calcGeneratorDuration({ calculatedDuration: null, next }, 1), maxGeneratorDuration);
    return { duration, easing: generateLinearEasing((progress) => sample(progress * duration).value, duration) };
};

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
        return { sample, decay: damping / (2 * mass), timing: undefined };
    };
    const tween = (duration: Duration.Duration, easing: string, definition: Easing) => {
        const ease = easingDefinitionToFunction(definition);
        const end = Duration.toMillis(duration);
        const share = (millis: number) => (millis < end ? ease(millis / end) : 1);
        const sample = (millis: number, span: number) => {
            const progress = share(millis);
            return { distance: span * progress, speed: velocityPerSecond(span * (share(millis + 1) - progress), 1), settled: millis >= end };
        };
        return { sample, decay: 0, timing: { duration: end, easing } };
    };
    return Curve.match(curve, {
        Spring: ({ visualDuration, bounce }) => {
            const seconds = Duration.toSeconds(visualDuration);
            return makeSpring({ visualDuration: seconds, bounce }, (2 * Math.PI) / seconds);
        },
        Physical: ({ _tag, ...options }) => makeSpring(options, Math.sqrt(options.stiffness / options.mass)),
        Bezier: ({ duration, points }) => tween(duration, cubicBezierAsString(points), points),
        Ease: ({ duration, name }) => tween(duration, supportedWaapiEasing[name], name === 'ease' ? [0.25, 0.1, 0.25, 1] : name),
        Linear: ({ duration, stops }) => {
            const easing = `linear(${['0', ...stops.map(({ offset, value }) => `${value} ${offset * 100}%`), '1'].join(', ')})`;
            return tween(duration, easing, interpolate([0, ...stops.map(Struct.get('offset')), 1], [0, ...stops.map(Struct.get('value')), 1]));
        },
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transition };
