import { Array, Duration, Equal, Number, Option, Schema, type Stream, Struct, UndefinedOr } from 'effect';
import { Mount } from 'effect/ui';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    item: Schema.optional(Schema.String),
    current: Schema.optional(Schema.String),
    enter: Schema.optional(Schema.Duration),
    exit: Schema.optional(Schema.Duration),
    travel: Schema.optional(Schema.Finite),
    suppressed: Schema.optional(Schema.Boolean),
    popup: Schema.optional(Schema.String),
    grace: Schema.optional(Schema.Duration),
});

interface Held {
    readonly last?: PointerEvent | undefined;
    readonly rest?: PointerEvent | undefined;
    readonly over: Option.Option<string>;
    readonly shown: Option.Option<string>;
    readonly current?: string | undefined;
    readonly from?: DOMRect | undefined;
    readonly nearest?: number | undefined;
    readonly beneath?: Option.Option<string> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sides = [
    { low: 'left', high: 'right' },
    { low: 'top', high: 'bottom' },
] as const;

const pixel = ({ clientX, clientY }: PointerEvent): DOMRect => new DOMRect(clientX, clientY, 1, 1);

const distance = (at: DOMRect, box: DOMRect): number => Math.hypot(...sides.map(({ low, high }) => Number.max(0, Number.max(box[low] - at[high], at[low] - box[high]))));

const joins = (at: DOMRect, one: DOMRect, other: DOMRect): boolean =>
    sides.every(({ low, high }) => {
        const ends = [Number.max(one[low], other[low]), Number.min(one[high], other[high])] as const;
        return at[high] >= Number.min(...ends) && at[low] <= Number.max(...ends);
    });

const reaches = (from: DOMRect, at: DOMRect, box: DOMRect): boolean => {
    const limits = sides.flatMap(({ low, high }) => [
        { slope: from[high] - at[low], start: box[high] - from[high] },
        { slope: at[high] - from[low], start: from[low] - box[low] },
    ]);
    const { least, most } = Array.reduce(limits, { least: 1, most: Infinity }, (span, { slope, start }) => {
        const scale = -start / slope || 0;
        return slope < 0 ? { ...span, most: Number.min(span.most, scale) } : { ...span, least: Number.max(span.least, scale) };
    });
    return least < most;
};

const under = (node: Element, event: PointerEvent, item: string | undefined): Option.Option<string> => {
    const path = event.composedPath();
    const inside = path.slice(0, path.indexOf(node) + 1).filter((element) => element instanceof Element);
    return Option.firstSomeOf(inside.map((element) => Option.fromNullOr(item === undefined ? '' : element.getAttribute(item))));
};

const pause = (over: Held['over'], { enter = Duration.zero, exit = Duration.zero }: typeof Args.Type) => (Option.isSome(over) ? enter : exit);

const turns = (held: Held, over: Held['over'], args: typeof Args.Type) => (Equal.equals(over, held.over) ? { state: held } : { state: { ...held, over }, after: pause(over, args) });

const opened = (node: Element, { shown }: Held, { item, popup }: typeof Args.Type) =>
    Option.gen(function* () {
        const selector = yield* Option.fromUndefinedOr(popup);
        const id = yield* shown;
        const root = node.getRootNode();
        const row = item === undefined ? node : yield* Option.fromNullOr(node.querySelector(`[${item}="${CSS.escape(id)}"]`));
        const panel = yield* Option.fromNullOr((root instanceof ShadowRoot ? root : node.ownerDocument).querySelector(selector));
        return { row, panel };
    }).pipe(Option.filter(({ panel }) => panel.checkVisibility()));

const steer = (node: Element, { from, nearest = Infinity, beneath, ...held }: Held, event: PointerEvent, over: Held['over'], args: typeof Args.Type) =>
    Option.match(opened(node, held, args), {
        onNone: () => turns(held, over, args),
        onSome: ({ row, panel }) => {
            const at = pixel(event);
            const box = panel.getBoundingClientRect();
            const away = distance(at, box);
            const lands = event.composedPath().includes(panel);
            const keeps = lands || Equal.equals(over, held.shown) || joins(at, row.getBoundingClientRect(), box);
            const nears = away < nearest && Equal.equals(held.over, held.shown);
            return !keeps && (nears || beneath !== undefined) && from !== undefined && reaches(from, at, box)
                ? { state: { ...held, from, nearest: Number.min(away, nearest), beneath: over }, after: nears ? Duration.max(args.grace ?? Duration.millis(40), pause(over, args)) : undefined }
                : turns(keeps ? { ...held, from: at, nearest: lands ? 0 : away } : held, keeps ? held.shown : over, args);
        },
    });

const follow = (node: Element, { rest, ...held }: Held, event: PointerEvent, args: typeof Args.Type) => {
    const { item, suppressed = false, travel = 2 } = args;
    const resting = suppressed || (rest !== undefined && Math.hypot(event.clientX - rest.clientX, event.clientY - rest.clientY) <= travel);
    const moved = held.last !== undefined && (held.last.clientX !== event.clientX || held.last.clientY !== event.clientY);
    return resting ? { state: { ...held, rest: suppressed ? event : rest, last: event } } : steer(node, { ...held, last: event }, event, moved ? under(node, event, item) : (held.beneath ?? held.over), args);
};

const overtake = (held: Held, { suppressed, current }: typeof Args.Type) => {
    const { last, over, shown } = held;
    const ends = suppressed === true && (Option.isSome(over) || Option.isSome(shown));
    const yields = current !== held.current && current !== Option.getOrUndefined(shown);
    return ends || yields ? { state: { last, rest: last, over: Option.none(), shown: Option.none(), current }, emit: ends && Option.isSome(shown) ? [Option.none()] : [] } : { state: { ...held, current } };
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<Option.Option<string>> =>
    track<typeof Args.Type, Held, Option.Option<string>>(
        {
            initial: { over: Option.none(), shown: Option.none() },
            listeners: [
                [node.ownerDocument, { pointermove: (held, event, now) => (event.pointerType === 'touch' ? undefined : follow(node, held, event, now)) }, { capture: true, passive: true }],
                [node, { pointerleave: (held, event, now) => steer(node, { ...held, last: event }, event, Option.none(), now) }],
            ],
            onElapsed: (held) => {
                const over = held.beneath ?? held.over;
                return Equal.equals(over, held.shown) ? undefined : { state: { ...Struct.omit(held, ['beneath', 'nearest']), over, shown: over, from: UndefinedOr.map(held.last, pixel) }, emit: [over] };
            },
            onFlush: overtake,
        },
        args,
        changes,
    );

const Hover = Object.assign(Mount.makeStream('Hover', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hover };
