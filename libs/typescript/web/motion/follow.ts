import { Effect, Record, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { wrap } from 'motion-utils';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Goal = Schema.Struct({ to: Schema.Finite, transition: Schema.optionalKey(Transition), cycle: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

const Args = Schema.Struct({ values: Schema.Record(Schema.TemplateLiteral(['--', Schema.String]), Goal), transition: Schema.optionalKey(Transition) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const draw = (node: HTMLElement, values: Readonly<Record<string, MotionValue>>, now: number): boolean =>
    Object.entries(values)
        .map(([name, moving]) => {
            const { value, velocity, settled } = moving.sample(now);
            node.style.setProperty(name, `${value}`);
            node.style.setProperty(`${name}-velocity`, `${velocity}`);
            return settled;
        })
        .every(Boolean);

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    HtmlSubscription.AnimationFrames.useSync(({ now, listen }) => {
        const aim = (held: Readonly<Record<string, MotionValue>>, { values, transition: shared = Transition.spring('200 millis') }: typeof Args.Type) => {
            const travels = MotionToken.hasTravel(node);
            return Record.map(values, ({ to, cycle, transition = shared }, name) => {
                const { [name]: value = MotionValue.rest(to) } = held;
                const goal = cycle === undefined ? to : value.to + wrap(-cycle / 2, cycle / 2, to - value.to);
                return travels ? value.retarget(goal, now(), transition) : MotionValue.rest(goal);
            });
        };
        const fly = (values: Readonly<Record<string, MotionValue>>) =>
            Effect.acquireRelease(
                Effect.sync(() => {
                    const stop = listen((time) => {
                        if (draw(node, values, time)) {
                            stop();
                        }
                    });
                    return stop;
                }),
                (stop) => Effect.sync(stop),
            );
        const first = aim({}, args);
        draw(node, first, now());
        return changes.pipe(
            Stream.mapAccum(
                () => first,
                (held, next) => {
                    const values = aim(held, next);
                    Struct.keys(held)
                        .flatMap((name) => (name in values ? [] : [name, `${name}-velocity`]))
                        .forEach((name) => {
                            node.style.removeProperty(name);
                        });
                    draw(node, values, now());
                    return [values, [values]];
                },
            ),
            Stream.switchMap((values) => Stream.callback<never>(() => fly(values))),
        );
    }).pipe(Stream.unwrap);

const Follow = Object.assign(Mount.makeStream('Follow', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Follow };
