import { Effect, Record, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { wrap } from 'motion-utils';
import { MotionToken } from '#/token';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Target = Schema.Struct({ to: Schema.Finite, transition: Schema.optionalKey(Transition), period: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

const Args = Schema.Struct({ properties: Schema.Record(Schema.TemplateLiteral(['--', Schema.String]), Target), transition: Schema.optionalKey(Transition) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const writeProperties = (node: HTMLElement, properties: Readonly<Record<string, MotionValue>>, now: number): boolean =>
    Object.entries(properties)
        .map(([name, moving]) => {
            const { value, velocity, settled } = moving.sample(now);
            node.style.setProperty(name, `${value}`);
            node.style.setProperty(`${name}-velocity`, `${velocity}`);
            return settled;
        })
        .every(Boolean);

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    HtmlSubscription.AnimationFrames.useSync(({ now, listen }) => {
        const retarget = (current: Readonly<Record<string, MotionValue>>, { properties, transition: defaultTransition = Transition.spring('200 millis') }: typeof Args.Type) => {
            const hasTravel = MotionToken.hasTravel(node);
            return Record.map(properties, ({ to, period, transition = defaultTransition }, name) => {
                const { [name]: value = MotionValue.rest(to) } = current;
                const target = period === undefined ? to : value.to + wrap(-period / 2, period / 2, to - value.to);
                return hasTravel ? value.retarget(target, now(), transition) : MotionValue.rest(target);
            });
        };
        const runFrames = (properties: Readonly<Record<string, MotionValue>>) =>
            Effect.acquireRelease(
                Effect.sync(() => {
                    const stopListening = listen((time) => {
                        if (writeProperties(node, properties, time)) {
                            stopListening();
                        }
                    });
                    return stopListening;
                }),
                (stopListening) => Effect.sync(stopListening),
            );
        const initial = retarget({}, args);
        writeProperties(node, initial, now());
        return changes.pipe(
            Stream.mapAccum(
                () => initial,
                (current, next) => {
                    const properties = retarget(current, next);
                    Struct.keys(current)
                        .flatMap((name) => (name in properties ? [] : [name, `${name}-velocity`]))
                        .forEach((name) => {
                            node.style.removeProperty(name);
                        });
                    writeProperties(node, properties, now());
                    return [properties, [properties]];
                },
            ),
            Stream.switchMap((properties) => Stream.callback<never>(() => runFrames(properties))),
        );
    }).pipe(Stream.unwrap);

const PropertyTransition = Object.assign(Mount.makeStream('PropertyTransition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PropertyTransition };
