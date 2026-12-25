import { Duration, Equal, Option, Schema, type Stream } from 'effect';
import { Mount } from 'effect/ui';
import { stirs } from '#/pointer/stirs';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ item: Schema.optional(Schema.String), enter: Schema.optional(Schema.Duration), exit: Schema.optional(Schema.Duration) });

interface Held {
    readonly last?: PointerEvent;
    readonly over: Option.Option<string>;
    readonly shown: Option.Option<string>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const under = (node: Element, event: PointerEvent, item: string | undefined): Option.Option<string> => {
    const path = event.composedPath();
    const inside = path.slice(0, path.indexOf(node) + 1).filter((element) => element instanceof Element);
    return Option.firstSomeOf(inside.map((element) => Option.fromNullOr(item === undefined ? '' : element.getAttribute(item))));
};

const turns = (held: Held, over: Held['over'], { enter = Duration.zero, exit = Duration.zero }: typeof Args.Type) => (Equal.equals(over, held.over) ? { state: held } : { state: { ...held, over }, after: Option.isSome(over) ? enter : exit });

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<Option.Option<string>> =>
    track<typeof Args.Type, Held, Option.Option<string>>(
        {
            initial: { over: Option.none(), shown: Option.none() },
            listeners: [
                [node.ownerDocument, { pointermove: (held, event, now) => (event.pointerType === 'touch' ? undefined : turns({ ...held, last: event }, stirs(held.last, event) ? under(node, event, now.item) : held.over, now)) }, { capture: true, passive: true }],
                [node, { pointerleave: (held, event, now) => turns({ ...held, last: event }, Option.none(), now) }],
            ],
            elapsed: ({ over, shown, ...held }) => (Equal.equals(over, shown) ? undefined : { state: { ...held, over, shown: over }, emit: [over] }),
        },
        args,
        changes,
    );

const Hover = Object.assign(Mount.makeStream('Hover', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hover };
