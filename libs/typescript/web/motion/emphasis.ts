import { Clock, Duration, Effect, Function, MutableRef, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { generateLinearEasing } from 'motion-dom';
import { Presence } from '#/presence';
import { MotionToken } from '#/token';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    trigger: Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]),
    offset: Schema.optionalKey(Presence.Keyframe),
    cycles: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    duration: Schema.optionalKey(Schema.Duration),
    delay: Schema.optionalKey(Schema.Duration),
    every: Schema.optionalKey(Schema.Duration),
    repetitions: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
    cooldown: Schema.optionalKey(Schema.Duration),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const framesOf = (offset: typeof Presence.Keyframe.Type): Keyframe[] => {
    const { x = '0px', y = '0px', scale = 1, rotate = '0deg', ...fades } = offset;
    return [
        { offset: 1, composite: 'add', translate: `calc(${x} * var(--inline-direction, 1) * var(--motion-travel, 1)) calc(${y} * var(--motion-travel, 1))`, scale: `calc(1 + ${scale - 1} * var(--motion-travel, 1))`, rotate: `calc(${rotate} * var(--motion-travel, 1))` },
        { offset: 1, ...fades },
    ];
};

const play = (node: HTMLElement, { trigger, offset, cycles = 0.5, duration, delay = Duration.zero, every = trigger === true ? Duration.seconds(1) : Duration.zero, repetitions = 1 }: typeof Args.Type): Option.Option<Animation> => {
    const themed = MotionToken.timing(node, 'effects-slow').duration;
    const run = duration === undefined ? themed : Duration.toMillis(duration);
    const interval = Math.max(run, Duration.toMillis(every));
    const curve = offset === undefined ? Function.identity<number> : (progress: number) => Math.sin(progress * cycles * 2 * Math.PI) * (1 - progress) ** Number.clamp(cycles - 0.5, { minimum: 0, maximum: 1 });
    const easing = generateLinearEasing((progress) => (progress * interval <= run ? curve((progress * interval) / run) : 0), interval);
    const fades = trigger !== true && (offset?.opacity !== undefined || offset?.filter !== undefined);
    const plays = themed > 0 && (fades || MotionToken.hasTravel(node));
    return plays ? Option.some(node.animate(offset === undefined ? { '--phase': ['0', '1'] } : framesOf(offset), { duration: interval, iterations: repetitions, delay: Duration.toMillis(delay), easing })) : Option.none();
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.suspend(() => {
        const due = MutableRef.make(-Infinity);
        const once = (options: typeof Args.Type) =>
            Effect.map(Clock.currentTimeMillis, (now) => {
                const played = now >= MutableRef.get(due) ? play(node, options) : Option.none();
                return due.pipe(MutableRef.update((held) => (Option.isSome(played) ? now + Duration.toMillis(options.cooldown ?? Duration.zero) : held)));
            });
        const again = (options: typeof Args.Type) =>
            Effect.suspend(() =>
                Option.match(play(node, options), {
                    onNone: () => Effect.sleep(options.every ?? Duration.seconds(1)),
                    onSome: (played) =>
                        Effect.callback<void>((resume) => {
                            ['finish', 'cancel'].forEach((ended) => {
                                played.addEventListener(ended, () => resume(Effect.void));
                            });
                        }),
                }),
            );
        return changes.pipe(
            Stream.changesWith((left, right) => left.trigger === right.trigger),
            Stream.zipWithIndex,
            Stream.switchMap(([options, index]) => {
                const changed = index > 0 && options.trigger !== false ? Stream.fromEffectDrain(once(options)) : Stream.empty;
                return options.trigger === true ? Stream.drain(Stream.fromEffectRepeat(again(options))) : changed;
            }),
        );
    });

const Emphasis = Object.assign(Mount.makeStream('Emphasis', { args: Args }, stream), { Args, play, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Emphasis };
