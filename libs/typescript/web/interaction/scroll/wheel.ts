import { Array, Duration, Schema, type Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { scrollContainers } from '#/scroll/containers';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const detent = 120;

// --- [TYPES] ---------------------------------------------------------------------------

const Axis = Schema.Literals(['inline', 'block']);

const Side = Schema.Literals(['inline-start', 'inline-end', 'block-start', 'block-end']);

const Args = Schema.Struct({ towards: Schema.optional(Schema.Array(Side)), step: Schema.optional(Schema.Finite.check(Schema.isGreaterThan(0))), gap: Schema.optional(Schema.Duration), focused: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Moved: { axis: Axis, travel: Schema.Finite, steps: Schema.Finite, by: Schema.Int, alt: Schema.Boolean, time: Schema.Finite }, Ended: { axis: Axis, travel: Schema.Finite } });

interface Turn {
    readonly owned: boolean;
    readonly axis: typeof Axis.Type;
    readonly line: number;
    readonly travel: number;
    readonly rest: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasRoom = (node: Element, { target }: WheelEvent, axis: typeof Axis.Type, delta: number) => {
    const around = target instanceof Element ? scrollContainers(target).map(({ element }) => element) : [];
    return Array.takeWhile(around, (element) => element !== node && node.contains(element)).some((element) => {
        const { scrollTop, scrollLeft, scrollHeight, scrollWidth, clientHeight, clientWidth } = element;
        const [offset, end] = axis === 'block' ? [scrollTop, scrollHeight - clientHeight] : [Math.abs(scrollLeft), scrollWidth - clientWidth];
        return delta < 0 ? offset > 0 : offset < end - 1;
    });
};

const lineOf = (node: Element) => {
    const { lineHeight, fontSize } = getComputedStyle(node);
    return Number.parseFloat(lineHeight) || Number.parseFloat(fontSize);
};

const notches = (event: WheelEvent, axis: typeof Axis.Type) => {
    const reported = Math.abs(Number(Reflect.get(event, axis === 'inline' ? 'wheelDeltaX' : 'wheelDeltaY') ?? 0)) / detent;
    return event.deltaMode === WheelEvent.DOM_DELTA_PIXEL && !(Number.isInteger(reported) && reported > 0) ? 0 : Math.max(1, reported);
};

const start = (node: HTMLElement, event: WheelEvent, { towards = Side.literals, focused = false }: typeof Args.Type): Turn => {
    const axis = Math.abs(event.deltaX) > Math.abs(event.deltaY) ? 'inline' : 'block';
    const delta = axis === 'block' ? event.deltaY : event.deltaX * (node.matches(':dir(rtl)') ? -1 : 1);
    const owned = event.cancelable && towards.includes(`${axis}-${delta < 0 ? 'start' : 'end'}`) && (!focused || node.matches(':focus-within')) && !hasRoom(node, event, axis, delta);
    return { owned, axis, line: lineOf(node), travel: 0, rest: 0 };
};

const turn = (node: HTMLElement, previous: Turn | undefined, event: WheelEvent, args: typeof Args.Type) => {
    const { step, gap = Duration.millis(100) } = args;
    const pixels = event.deltaMode === WheelEvent.DOM_DELTA_PIXEL;
    const now = previous ?? start(node, event, args);
    const { owned, axis, line } = now;
    const unit = event.deltaMode === WheelEvent.DOM_DELTA_PAGE ? node.clientHeight : line;
    const delta = (axis === 'block' ? event.deltaY : event.deltaX * (node.matches(':dir(rtl)') ? -1 : 1)) * (pixels ? 1 : unit);
    const notched = notches(event, axis);
    const steps = notched === 0 ? delta / (step ?? line) : Math.sign(delta) * notched;
    const total = (Math.sign(now.rest) === -Math.sign(delta) ? 0 : now.rest) + steps;
    const by = Math.trunc(total);
    const next = { ...now, travel: now.travel + delta, rest: total - by };
    return { state: next, after: gap, ...(owned && { consume: true, emit: delta === 0 ? [] : [Event.Moved({ axis, travel: next.travel, steps, by, alt: event.altKey, time: event.timeStamp })] }) };
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> =>
    track<typeof Args.Type, Turn | undefined, typeof Event.Type>(
        {
            initial: undefined,
            listeners: [[node, { wheel: (previous, event, now) => (event.ctrlKey ? undefined : turn(node, previous, event, now)) }, { passive: false }]],
            onElapsed: (previous) => ({ state: undefined, emit: previous?.owned === true ? [Event.Ended({ axis: previous.axis, travel: previous.travel })] : [] }),
        },
        args,
        changes,
    );

const Wheel = Object.assign(Mount.makeStream('Wheel', { args: Args }, stream), { Args, Axis, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Wheel };
