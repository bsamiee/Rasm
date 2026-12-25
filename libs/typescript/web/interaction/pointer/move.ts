import { Data, Effect, Number, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { stirs } from '#/pointer/stirs';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const slop = 8;

const touchActions = { inline: 'pan-y', block: 'pan-x', both: 'none' };

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Place = Schema.Struct({ inline: Schema.Finite, block: Schema.Finite });

const Facts = Schema.Struct({ time: Schema.Finite, ...Point.fields, local: Point, at: Place, pointerType: Schema.String, ...Struct.Record(['shift', 'alt', 'ctrl', 'meta'], Schema.Boolean) });

const Dragged = { ...Facts.fields, offset: Place };

const Event = UiSchema.TaggedEnum({ Hovered: Facts.fields, Left: {}, Started: Dragged, Moved: Dragged, Ended: Dragged, Cancelled: { reason: Schema.Literals(['escape', 'interrupted', 'blur', 'disabled']) } });

const Args = Schema.Struct({
    axis: Schema.optional(Schema.Literals(['inline', 'block'])),
    button: Schema.optional(Schema.Int),
    threshold: Schema.optional(Schema.Finite),
    hold: Schema.optional(Schema.Duration),
    handle: Schema.optional(Schema.String),
    ignore: Schema.optional(Schema.String),
    hover: Schema.optional(Schema.Boolean),
    disabled: Schema.optional(Schema.Boolean),
});

interface Pressed {
    readonly down: PointerEvent;
    readonly last: PointerEvent;
}

type Press = Data.TaggedEnum<{ readonly Idle: { readonly last?: PointerEvent; readonly over: boolean }; readonly Down: Pressed; readonly Moving: Pressed; readonly Escaped: Pressed; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle({ over: false });

const within = (node: Element, { target }: globalThis.Event, selector: string) => target instanceof Element && node.contains(target.closest(selector));

const owns = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, Pressed> => 'down' in press && press.down.pointerId === pointerId;

const waits = ({ pointerType }: PointerEvent, { hold }: typeof Args.Type) => hold !== undefined && pointerType === 'touch';

const place = (node: Element, event: PointerEvent): typeof Facts.Type => {
    const { left, top, width, height } = node.getBoundingClientRect();
    const local = { x: event.clientX - left, y: event.clientY - top };
    const share = (distance: number, extent: number) => (extent === 0 ? 0 : Number.clamp(distance / extent, { minimum: 0, maximum: 1 }));
    return { time: event.timeStamp, x: event.clientX, y: event.clientY, local, at: { inline: share(node.matches(':dir(rtl)') ? width - local.x : local.x, width), block: share(local.y, height) }, pointerType: event.pointerType, shift: event.shiftKey, alt: event.altKey, ctrl: event.ctrlKey, meta: event.metaKey };
};

const dragged = (node: Element, down: PointerEvent, event: PointerEvent) => ({ ...place(node, event), offset: { inline: (event.clientX - down.clientX) * (node.matches(':dir(rtl)') ? -1 : 1), block: event.clientY - down.clientY } });

const starts = (node: Element, down: PointerEvent) => ({ state: Press.Moving({ down, last: down }), emit: [Event.Started(dragged(node, down, down))] });

const stop = (press: Press, reason: 'interrupted' | 'blur' | 'disabled') => ({ state: idle, emit: Press.$is('Moving')(press) ? [Event.Cancelled({ reason })] : [] });

const refuse = (press: Press) => ('down' in press ? { state: press, take: true } : undefined);

const followsRelease = ({ button }: PointerEvent, event: MouseEvent): boolean => event.button === button && (event.type === 'contextmenu' || event.detail > 0);

const follow = (press: Press, event: MouseEvent) => (Press.$is('Released')(press) && followsRelease(press.last, event) ? { state: press, take: true } : undefined);

const settle = (press: Press) => (Press.$is('Released')(press) ? { state: Press.Idle({ last: press.last, over: false }) } : undefined);

const interrupt = (press: Press, event: PointerEvent) => (owns(press, event) ? stop(press, 'interrupted') : undefined);

const drag = (node: Element, press: Extract<Press, Pressed>, event: PointerEvent, args: typeof Args.Type) => {
    const { down, last } = press;
    const moved = dragged(node, down, event);
    const { inline, block } = moved.offset;
    const pressed = Press.$is('Down')(press);
    const waiting = pressed && waits(down, args);
    const travelled = args.axis === undefined || waiting ? Math.hypot(inline, block) : Math.abs(moved.offset[args.axis]);
    const begins = pressed && !waiting && travelled >= (args.threshold ?? 0);
    const reports = [...(begins ? starts(node, down).emit : []), ...((begins || Press.$is('Moving')(press)) && stirs(last, event) ? [Event.Moved(moved)] : [])];
    return event.buttons === 0 || (waiting && travelled > slop) ? stop(press, 'interrupted') : { state: begins ? Press.Moving({ down, last: event }) : { ...press, last: event }, emit: reports };
};

const hovers = (node: Element, press: Press, event: PointerEvent, { hover, disabled }: typeof Args.Type) => {
    const inside = stirs(press.last, event) && event.composedPath().includes(node);
    return hover === true && disabled !== true && event.pointerType !== 'touch' && !('down' in press) ? { state: Press.Idle({ last: event, over: inside || (Press.$is('Idle')(press) && press.over) }), emit: inside ? [Event.Hovered(place(node, event))] : [] } : undefined;
};

const presses = (node: Element, press: Press, event: PointerEvent, args: typeof Args.Type) => {
    const { button = 0, threshold = 0, hold, handle, ignore, disabled } = args;
    const waiting = waits(event, args);
    const begins = disabled !== true && !('down' in press) && event.button === button && event.isPrimary && (handle === undefined || within(node, event, handle)) && (ignore === undefined || !within(node, event, ignore));
    const down = threshold === 0 && !waiting ? starts(node, event) : { state: Press.Down({ down: event, last: event }), after: waiting ? hold : undefined };
    return begins ? down : undefined;
};

const leaves = (press: Press, event: PointerEvent, { hover }: typeof Args.Type) => {
    const released = Press.$is('Released')(press);
    return hover === true && (released || (Press.$is('Idle')(press) && press.over)) ? { state: released ? press : Press.Idle({ last: event, over: false }), emit: [Event.Left()] } : undefined;
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> =>
    track<typeof Args.Type, Press, typeof Event.Type>(
        {
            initial: idle,
            listeners: [
                [
                    node.ownerDocument,
                    {
                        pointerdown: (press, event) => settle(press) ?? interrupt(press, event),
                        pointercancel: interrupt,
                        pointermove: (press, event, now) => (owns(press, event) ? drag(node, press, event, now) : hovers(node, press, event, now)),
                        pointerup: (press, event) => (owns(press, event) ? { state: Press.$is('Down')(press) ? idle : Press.Released({ last: event }), emit: Press.$is('Moving')(press) ? [Event.Ended(dragged(node, press.down, event))] : [] } : undefined),
                        keydown: (press, { key }) => (Press.$is('Moving')(press) && key === 'Escape' ? { state: Press.Escaped(press), emit: [Event.Cancelled({ reason: 'escape' })], take: true } : undefined),
                        dragstart: refuse,
                        selectstart: refuse,
                        contextmenu: (press, event, now) => ('down' in press && (press.down.button === 2 || waits(press.down, now)) ? { state: press, take: true } : follow(press, event)),
                        click: follow,
                        auxclick: follow,
                    },
                    { capture: true },
                ],
                [node, { pointerdown: (press, event, now) => presses(node, press, event, now), pointerleave: leaves }],
                [node, { touchmove: (press, { cancelable }, now) => ('down' in press && cancelable && waits(press.down, now) ? refuse(press) : undefined) }, { passive: false }],
                [node.ownerDocument.defaultView ?? globalThis.window, { blur: (press) => ('down' in press ? stop(press, 'blur') : undefined) }],
            ],
            flushed: (press, { disabled }) => (disabled === true && 'down' in press ? stop(press, 'disabled') : undefined),
            elapsed: (press, now) => (Press.$is('Down')(press) && waits(press.down, now) ? starts(node, press.down) : undefined),
            draw: (press, before, { axis = 'both' as const, hold, disabled }) => {
                const [moving, moved] = [press, before].map((state) => (Press.$is('Moving')(state) ? state.down.pointerId : undefined));
                const [captured, released] = moving === moved ? [] : [moving, moved];
                node.style.setProperty('touch-action', disabled === true || hold !== undefined ? null : touchActions[axis]);
                node.toggleAttribute('data-moving', moving !== undefined);
                UndefinedOr.map(released !== undefined && node.hasPointerCapture(released) ? released : undefined, (id) => node.releasePointerCapture(id));
                UndefinedOr.map(captured, (id) => node.setPointerCapture(id));
            },
        },
        args,
        changes,
    ).pipe(Stream.ensuring(Effect.sync(() => node.style.removeProperty('touch-action'))));

const Move = Object.assign(Mount.makeStream('Move', { args: Args }, stream), { Args, Event, stream, followsRelease });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Move };
