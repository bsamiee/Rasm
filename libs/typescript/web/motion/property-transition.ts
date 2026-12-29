import { Effect, MutableRef, Record, Schema, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { wrap } from 'motion-utils';
import { attach } from '#/attach';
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

const stream = attach<typeof Args.Type, never>(
    Effect.fnUntraced(function* ({ node, latest }) {
        const { now, listen } = yield* HtmlSubscription.AnimationFrames;
        const current = MutableRef.make(Record.map(latest().properties, ({ to }) => MotionValue.rest(to)));
        const drawing = MutableRef.make<(() => void) | undefined>(undefined);
        const draw = (time: number): void => {
            const active = MutableRef.get(drawing);
            const settled = writeProperties(node, MutableRef.get(current), time);
            (settled ? active : undefined)?.();
            MutableRef.set(drawing, settled ? undefined : (active ?? listen(draw)));
        };
        yield* Effect.addFinalizer(() => Effect.sync(() => MutableRef.get(drawing)?.()));
        draw(now());
        return ({ properties, transition: defaultTransition = Transition.spring('200 millis') }) => {
            const time = now();
            const hasTravel = MotionToken.hasTravel(node);
            const previous = MutableRef.get(current);
            Struct.keys(previous)
                .filter((name) => !(name in properties))
                .forEach((name) => {
                    node.style.removeProperty(name);
                    node.style.removeProperty(`${name}-velocity`);
                });
            MutableRef.set(
                current,
                Record.map(properties, ({ to, period, transition = defaultTransition }, name) => {
                    const value = previous[name] ?? MotionValue.rest(to);
                    const target = period === undefined ? to : value.to + wrap(-period / 2, period / 2, to - value.to);
                    return hasTravel ? value.retarget(target, time, transition) : MotionValue.rest(target);
                }),
            );
            draw(time);
        };
    }),
);

const PropertyTransition = Object.assign(Mount.makeStream('PropertyTransition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PropertyTransition };
