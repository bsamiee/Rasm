import { Effect, Record, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { wrap } from 'motion-utils';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Goal = Schema.Struct({ to: Schema.Finite, transition: Schema.optionalKey(Transition), cycle: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

const Options = Schema.Struct({ values: Schema.Record(Schema.TemplateLiteral(['--', Schema.String]), Goal), transition: Schema.optionalKey(Transition) });

interface Flight {
    readonly value: MotionValue;
    readonly transition: Transition;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const draw = (node: HTMLElement, flights: Readonly<Record<string, Flight>>, now: number): boolean =>
    Object.entries(flights)
        .map(([name, flight]) => {
            const { value, velocity, settled } = flight.value.at(now, flight.transition);
            node.style.setProperty(name, `${value}`);
            node.style.setProperty(`${name}-velocity`, `${velocity}`);
            return settled;
        })
        .every(Boolean);

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    HtmlSubscription.AnimationFrames.useSync(({ now, listen }) => {
        const aim = (held: Readonly<Record<string, Flight>>, { values, transition: shared = Transition.spring('200 millis') }: typeof Options.Type) => {
            const travels = MotionToken.hasTravel(node);
            return Record.map(values, ({ to, cycle, transition = shared }, name): Flight => {
                const { [name]: flight = { value: MotionValue.rest(to), transition } } = held;
                const goal = cycle === undefined ? to : flight.value.to + wrap(-cycle / 2, cycle / 2, to - flight.value.to);
                const value = travels ? flight.value.toward(goal, now(), flight.transition) : MotionValue.rest(goal);
                return value === flight.value ? flight : { value, transition };
            });
        };
        const fly = (flights: Readonly<Record<string, Flight>>) =>
            Effect.acquireRelease(
                Effect.sync(() => {
                    const stop = listen((time) => {
                        if (draw(node, flights, time)) {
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
                    const flights = aim(held, next);
                    Struct.keys(held)
                        .flatMap((name) => (name in flights ? [] : [name, `${name}-velocity`]))
                        .forEach((name) => {
                            node.style.removeProperty(name);
                        });
                    draw(node, flights, now());
                    return [flights, [flights]];
                },
            ),
            Stream.switchMap((flights) => Stream.callback<never>(() => fly(flights))),
        );
    }).pipe(Stream.unwrap);

const Follow = Object.assign(Mount.makeStream('Follow', { args: Options }, stream), { Options, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Follow };
