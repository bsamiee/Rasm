import { Effect, Equal, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ amount: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))), repeat: Schema.optionalKey(Schema.Boolean) });

const Event = Schema.Struct({ isShown: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => {
    const until = (isShown: boolean, threshold: number) => HtmlMount.onScreen(node, { threshold }).pipe(Stream.filter(Equal.equals(isShown)), Stream.runHead);
    const pose = (isPosed: boolean) => {
        ['data-instant', 'data-starting-style'].forEach((attribute) => {
            node.toggleAttribute(attribute, isPosed);
        });
        return node.getBoundingClientRect();
    };
    const hide = Effect.sync(() => {
        const rest = node.getBoundingClientRect();
        const posed = pose(true);
        const width = Math.min(rest.right, posed.right) - Math.max(rest.left, posed.left);
        const height = Math.min(rest.bottom, posed.bottom) - Math.max(rest.top, posed.top);
        return Number.divide(Math.max(0, width) * Math.max(0, height), posed.width * posed.height).pipe(Option.getOrElse(() => 1));
    });
    const show = Effect.sync(() => pose(false));
    return Stream.switchMap(changes, ({ amount = 0, repeat = false }) => {
        const round = Stream.fromEffect(Effect.andThen(until(false, 0), hide)).pipe(Stream.flatMap((reachable) => Stream.concat(Stream.succeed({ isShown: false }), Stream.fromEffect(until(true, amount * reachable).pipe(Effect.andThen(show), Effect.as({ isShown: true }))))));
        const rounds = repeat ? Stream.forever(round) : Stream.empty;
        return HtmlMount.onScreen(node, {}).pipe(
            Stream.take(1),
            Stream.flatMap((isShown) => Stream.concat(isShown ? Stream.succeed({ isShown }) : round, rounds)),
        );
    });
};

const Arrival = Object.assign(Mount.makeStream('Arrival', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arrival };
