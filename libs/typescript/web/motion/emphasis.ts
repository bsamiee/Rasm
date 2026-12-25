import { Clock, Duration, Effect, Function, MutableRef, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { generateLinearEasing } from 'motion-dom';
import { Presence } from '#/presence';
import { MotionToken } from '#/token';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    trigger: Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]),
    keyframe: Schema.optionalKey(Presence.Keyframe),
    cycles: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    duration: Schema.optionalKey(Schema.Duration),
    delay: Schema.optionalKey(Schema.Duration),
    interval: Schema.optionalKey(Schema.Duration),
    iterations: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    cooldown: Schema.optionalKey(Schema.Duration),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const keyframesOf = (keyframe: typeof Presence.Keyframe.Type): Keyframe[] => {
    const { x = '0px', y = '0px', scale = 1, rotate = '0deg', ...fades } = keyframe;
    return [
        { offset: 1, composite: 'add', translate: `calc(${x} * var(--inline-direction, 1) * var(--motion-travel, 1)) calc(${y} * var(--motion-travel, 1))`, scale: `calc(1 + ${scale - 1} * var(--motion-travel, 1))`, rotate: `calc(${rotate} * var(--motion-travel, 1))` },
        { offset: 1, ...fades },
    ];
};

const play = (node: HTMLElement, { trigger, keyframe, cycles = 0.5, duration, delay = Duration.zero, interval = trigger === true ? Duration.seconds(1) : Duration.zero, iterations = 1 }: typeof Args.Type): Option.Option<Animation> => {
    const themeDuration = MotionToken.timing(node, 'effects-slow').duration;
    const playDuration = duration === undefined ? themeDuration : Duration.toMillis(duration);
    const iterationDuration = Math.max(playDuration, Duration.toMillis(interval));
    const curve = keyframe === undefined ? Function.identity<number> : (progress: number) => Math.sin(progress * cycles * 2 * Math.PI) * (1 - progress) ** Number.clamp(cycles - 0.5, { minimum: 0, maximum: 1 });
    const easing = generateLinearEasing((progress) => (progress * iterationDuration <= playDuration ? curve((progress * iterationDuration) / playDuration) : 0), iterationDuration);
    const hasFade = trigger !== true && (keyframe?.opacity !== undefined || keyframe?.filter !== undefined);
    const canPlay = themeDuration > 0 && (hasFade || MotionToken.hasTravel(node));
    return canPlay ? Option.some(node.animate(keyframe === undefined ? { '--phase': ['0', '1'] } : keyframesOf(keyframe), { duration: iterationDuration, iterations, delay: Duration.toMillis(delay), easing })) : Option.none();
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.suspend(() => {
        const nextAllowedTime = MutableRef.make(-Infinity);
        const playOnce = (options: typeof Args.Type) =>
            Effect.map(Clock.currentTimeMillis, (now) => {
                const animation = now >= MutableRef.get(nextAllowedTime) ? play(node, options) : Option.none();
                return nextAllowedTime.pipe(MutableRef.update((previousTime) => (Option.isSome(animation) ? now + Duration.toMillis(options.cooldown ?? Duration.zero) : previousTime)));
            });
        const playContinuously = (options: typeof Args.Type) =>
            Effect.suspend(() =>
                Option.match(play(node, options), {
                    onNone: () => Effect.sleep(options.interval ?? Duration.seconds(1)),
                    onSome: (animation) =>
                        Effect.callback<void>((resume) => {
                            ['finish', 'cancel'].forEach((type) => {
                                animation.addEventListener(type, () => resume(Effect.void));
                            });
                        }),
                }),
            );
        return changes.pipe(
            Stream.changesWith((left, right) => left.trigger === right.trigger),
            Stream.zipWithIndex,
            Stream.switchMap(([options, index]) => {
                const playOnChange = index > 0 && options.trigger !== false ? Stream.fromEffectDrain(playOnce(options)) : Stream.empty;
                return options.trigger === true ? Stream.drain(Stream.fromEffectRepeat(playContinuously(options))) : playOnChange;
            }),
        );
    });

const Emphasis = Object.assign(Mount.makeStream('Emphasis', { args: Args }, stream), { Args, play, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Emphasis };
