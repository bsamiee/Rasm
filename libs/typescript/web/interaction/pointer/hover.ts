import { Array, Duration, Equal, Number, Option, Schema, type Stream } from 'effect';
import { Mount } from 'effect/ui';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const sides = [
    { low: 'left', high: 'right' },
    { low: 'top', high: 'bottom' },
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    item: Schema.optional(Schema.String),
    current: Schema.optional(Schema.String),
    enterDelay: Schema.optional(Schema.Duration),
    exitDelay: Schema.optional(Schema.Duration),
    threshold: Schema.optional(Schema.Finite),
    suppressed: Schema.optional(Schema.Boolean),
    popup: Schema.optional(Schema.String),
    grace: Schema.optional(Schema.Duration),
});

interface State {
    readonly last?: PointerEvent | undefined;
    readonly rest?: PointerEvent | undefined;
    readonly from?: PointerEvent | undefined;
    readonly farthest?: number | undefined;
    readonly over: Option.Option<string>;
    readonly shown: Option.Option<string>;
    readonly current?: string | undefined;
    readonly unanswered: readonly (string | undefined)[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const apart = (one: PointerEvent, other: PointerEvent): number => Math.hypot(one.clientX - other.clientX, one.clientY - other.clientY);

const pixel = ({ clientX, clientY }: PointerEvent): DOMRect => new DOMRect(clientX, clientY, 1, 1);

const isBetween = (at: DOMRect, one: DOMRect, other: DOMRect): boolean =>
    sides.every(({ low, high }) => {
        const ends = [Number.max(one[low], other[low]), Number.min(one[high], other[high])] as const;
        return at[high] >= Number.min(...ends) && at[low] <= Number.max(...ends);
    });

const leadsTo = (from: DOMRect, at: DOMRect, box: DOMRect): boolean => {
    const limits = sides.flatMap(({ low, high }) => [
        { slope: from[high] - at[low], start: box[high] - from[high] },
        { slope: at[high] - from[low], start: from[low] - box[low] },
    ]);
    const scales = (rises: boolean) => limits.filter(({ slope }) => slope >= 0 === rises).map(({ slope, start }) => -start / slope || 0);
    return Number.max(1, Number.ReducerMax.combineAll(scales(true))) < Number.ReducerMin.combineAll(scales(false));
};

const itemAt = (node: Element, event: PointerEvent, item: string | undefined): State['over'] => {
    const path = event.composedPath();
    return Array.findFirst(path.slice(0, path.indexOf(node) + 1), (part) => (part instanceof Element ? Option.fromNullOr(item === undefined ? '' : part.getAttribute(item)) : Option.none()));
};

const opened = (node: Element, { shown }: State, { item, popup }: typeof Args.Type) =>
    Option.gen(function* () {
        const selector = yield* Option.fromUndefinedOr(popup);
        const id = yield* shown;
        const root = node.getRootNode();
        const row = item === undefined ? node : yield* Option.fromNullOr(node.querySelector(`[${item}="${CSS.escape(id)}"]`));
        const panel = yield* Array.findFirst((root instanceof ShadowRoot ? root : node.ownerDocument).querySelectorAll(selector), (found) => found.checkVisibility());
        return { row, panel };
    });

const steer = (node: Element, state: State, event: PointerEvent, over: State['over'], args: typeof Args.Type) => {
    const { enterDelay = Duration.zero, exitDelay = Duration.zero, grace = Duration.millis(40) } = args;
    const { shown, from, farthest } = state;
    const delay = Option.isSome(over) ? enterDelay : exitDelay;
    const stays = { state: { ...state, last: event, over: shown, from: event, farthest: undefined } };
    const setTarget = { state: { ...state, last: event, over, from: undefined, farthest: undefined }, after: from === undefined && Equal.equals(over, state.over) ? undefined : delay };
    const crosses = () =>
        Option.match(opened(node, state, args), {
            onNone: () => setTarget,
            onSome: ({ row, panel }) => {
                const at = pixel(event);
                const box = panel.getBoundingClientRect();
                const away = apart(from ?? event, event);
                const advances = farthest === undefined || away > farthest;
                const waits = { state: { ...state, last: event, over, farthest: advances ? away : farthest }, after: advances ? Duration.max(grace, delay) : undefined };
                const goes = from !== undefined && leadsTo(pixel(from), at, box) ? waits : setTarget;
                return event.composedPath().includes(panel) || isBetween(at, row.getBoundingClientRect(), box) ? stays : goes;
            },
        });
    return Equal.equals(over, shown) ? stays : crosses();
};

const follow = (node: Element, { rest, ...state }: State, event: PointerEvent, args: typeof Args.Type) => {
    const { item, suppressed = false, threshold = 2 } = args;
    const { last, over } = state;
    const rests = suppressed || (rest !== undefined && apart(rest, event) <= threshold);
    const moved = last !== undefined && apart(last, event) > 0;
    return rests ? { state: { ...state, rest: suppressed ? event : rest, last: event } } : steer(node, state, event, moved ? itemAt(node, event, item) : over, args);
};

const report = (state: State) => {
    const { over, shown, last, unanswered } = state;
    const id = Option.getOrUndefined(over);
    return Equal.equals(over, shown) ? undefined : { state: { ...state, shown: over, from: last, farthest: undefined, unanswered: [...Array.difference(unanswered, [id]), id] }, emit: [over] };
};

const yieldTo = (state: State, { suppressed = false, current }: typeof Args.Type) => {
    const { last, over, shown, unanswered } = state;
    const ends = suppressed && (Option.isSome(over) || Option.isSome(shown));
    const changes = current !== state.current;
    const answers = changes ? { state: { ...state, current, unanswered: unanswered.slice(unanswered.indexOf(current) + 1) } } : undefined;
    return ends || (changes && !unanswered.includes(current)) ? { state: { last, rest: last, over: Option.none(), shown: Option.none(), current, unanswered: [] }, emit: ends && Option.isSome(shown) ? [Option.none()] : [] } : answers;
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<Option.Option<string>> => {
    const move = (state: State, event: PointerEvent, now: typeof Args.Type) => (event.pointerType === 'touch' ? undefined : follow(node, state, event, now));
    const leave = (state: State, event: PointerEvent, now: typeof Args.Type) => (event.pointerType === 'touch' ? undefined : steer(node, state, event, Option.none(), now));
    return track<typeof Args.Type, State, Option.Option<string>>(
        {
            initial: { over: Option.none(), shown: Option.none(), unanswered: [] },
            listeners: [
                [node.ownerDocument, { pointermove: move, pointerover: move }, { capture: true, passive: true }],
                [node, { pointerleave: leave }],
                [node.ownerDocument.documentElement, { pointerleave: (state, event, now) => leave(state, event, { ...now, popup: undefined }) }],
            ],
            onElapsed: report,
            onFlush: yieldTo,
        },
        args,
        changes,
    );
};

const Hover = Object.assign(Mount.makeStream('Hover', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hover };
