import { Effect, Equal, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ amount: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))), repeat: Schema.optionalKey(Schema.Boolean) });

const Event = Schema.Struct({ isShown: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => {
    const waitForIntersection = (isShown: boolean, threshold: number) => HtmlMount.onScreen(node, { threshold }).pipe(Stream.filter(Equal.equals(isShown)), Stream.runHead);
    const setStartingStyle = (isStarting: boolean) => {
        ['data-instant', 'data-starting-style'].forEach((attribute) => {
            node.toggleAttribute(attribute, isStarting);
        });
        return node.getBoundingClientRect();
    };
    const hide = Effect.sync(() => {
        const endBox = node.getBoundingClientRect();
        const startBox = setStartingStyle(true);
        const width = Math.min(endBox.right, startBox.right) - Math.max(endBox.left, startBox.left);
        const height = Math.min(endBox.bottom, startBox.bottom) - Math.max(endBox.top, startBox.top);
        return Number.divide(Math.max(0, width) * Math.max(0, height), startBox.width * startBox.height).pipe(Option.getOrElse(() => 1));
    });
    const show = Effect.sync(() => setStartingStyle(false));
    return Stream.switchMap(changes, ({ amount = 0, repeat = false }) => {
        const cycle = Stream.fromEffect(Effect.andThen(waitForIntersection(false, 0), hide)).pipe(Stream.flatMap((visibleShare) => Stream.concat(Stream.succeed({ isShown: false }), Stream.fromEffect(waitForIntersection(true, amount * visibleShare).pipe(Effect.andThen(show), Effect.as({ isShown: true }))))));
        const cycles = repeat ? Stream.forever(cycle) : Stream.empty;
        return HtmlMount.onScreen(node, {}).pipe(
            Stream.take(1),
            Stream.flatMap((isShown) => Stream.concat(isShown ? Stream.succeed({ isShown }) : cycle, cycles)),
        );
    });
};

const Entrance = Object.assign(Mount.makeStream('Entrance', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entrance };
