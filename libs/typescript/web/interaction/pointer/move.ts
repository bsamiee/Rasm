import { Array, Data, Duration, Number, type Record, Schema, type Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { isVirtualPress } from '#/pointer/virtual-press';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const shake: Record.ReadonlyRecord<string, number> = { mouse: 4, pen: 8, touch: 8 };

const pans = { inline: ['pan-y'], block: ['pan-x'], dominant: [] };

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Place = Schema.Struct({ inline: Schema.Finite, block: Schema.Finite });

const Axis = Schema.Literals(['inline', 'block']);

const Sample = { time: Schema.Finite, ...Point.fields, local: Point, fraction: Place, pointerType: Schema.String, ...Struct.Record(['shift', 'alt', 'ctrl', 'meta'], Schema.Boolean) };

const Dragged = { ...Sample, offset: Place, velocity: Place };

const Event = UiSchema.TaggedEnum({ Hovered: Sample, Exited: {}, Started: Dragged, Moved: Dragged, Ended: Dragged, Cancelled: { reason: Schema.Literals(['escape', 'interrupted', 'blur', 'disabled']) } });

const Args = Schema.Struct({
    axis: Schema.optional(Schema.Union([Axis, Schema.Literal('dominant'), Schema.Struct({ touch: Axis })])),
    button: Schema.optional(Schema.Int),
    threshold: Schema.optional(Schema.Finite),
    hold: Schema.optional(Schema.Duration),
    pinch: Schema.optional(Schema.Boolean),
    velocityWindow: Schema.optional(Schema.Duration),
    handle: Schema.optional(Schema.String),
    ignore: Schema.optional(Schema.String),
    hover: Schema.optional(Schema.Boolean),
    disabled: Schema.optional(Schema.Boolean),
});

interface Pressed {
    readonly down: PointerEvent;
    readonly recent: Array.NonEmptyReadonlyArray<PointerEvent>;
    readonly along?: typeof Axis.Type | undefined;
}

type Press = Data.TaggedEnum<{ readonly Idle: { readonly last?: PointerEvent; readonly over: boolean }; readonly Down: Pressed; readonly Moving: Pressed; readonly Escaped: Pressed; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle({ over: false });

const lastOf = (press: Press): PointerEvent | undefined => ('recent' in press ? Array.lastNonEmpty(press.recent) : press.last);

const hasMoved = (last: PointerEvent | undefined, { clientX, clientY }: PointerEvent): boolean => last !== undefined && (last.clientX !== clientX || last.clientY !== clientY);

const isSamePointer = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, Pressed> => 'down' in press && press.down.pointerId === pointerId;

const within = (node: Element, { target }: globalThis.Event, selector: string) => target instanceof Element && node.contains(target.closest(selector));

const isTouchHold = ({ pointerType }: PointerEvent, { hold }: typeof Args.Type) => hold !== undefined && pointerType === 'touch';

const axisOf = ({ axis }: typeof Args.Type, pointerType: string) => {
    const bound = pointerType === 'touch' && typeof axis === 'object' ? axis.touch : undefined;
    return typeof axis === 'string' ? axis : bound;
};

const thresholdOf = ({ threshold }: typeof Args.Type, { pointerType }: PointerEvent): number => threshold ?? shake[pointerType] ?? 0;

const touchAction = (args: typeof Args.Type): string => Array.match([...pans[axisOf(args, 'touch') ?? 'dominant'], ...(args.pinch === false ? [] : ['pinch-zoom'])], { onEmpty: () => 'none', onNonEmpty: Array.join(' ') });

// --- [FACTS]

const sample = (node: Element, event: PointerEvent) => {
    const { left, right, top, width, height } = node.getBoundingClientRect();
    const { clientX, clientY } = event;
    const share = (distance: number, extent: number) => (extent === 0 ? 0 : Number.clamp(distance / extent, { minimum: 0, maximum: 1 }));
    return {
        time: event.timeStamp,
        x: clientX,
        y: clientY,
        local: { x: clientX - left, y: clientY - top },
        fraction: { inline: share(node.matches(':dir(rtl)') ? right - clientX : clientX - left, width), block: share(clientY - top, height) },
        pointerType: event.pointerType,
        shift: event.shiftKey,
        alt: event.altKey,
        ctrl: event.ctrlKey,
        meta: event.metaKey,
    };
};

const travel = (node: Element, from: PointerEvent, to: PointerEvent): typeof Place.Type => ({ inline: (to.clientX - from.clientX) * (node.matches(':dir(rtl)') ? -1 : 1), block: to.clientY - from.clientY });

const sampleDrag = (node: Element, { down, recent, along }: Pressed) => {
    const last = Array.lastNonEmpty(recent);
    const oldest = Array.headNonEmpty(recent);
    const seconds = (last.timeStamp - oldest.timeStamp) / 1000;
    const kept = ({ inline, block }: typeof Place.Type) => ({ inline: along === 'block' ? 0 : inline, block: along === 'inline' ? 0 : block });
    const passed = travel(node, oldest, last);
    return { ...sample(node, last), offset: kept(travel(node, down, last)), velocity: kept(seconds > 0 ? { inline: passed.inline / seconds, block: passed.block / seconds } : { inline: 0, block: 0 }) };
};

const follow = ({ down, recent, along }: Pressed, event: PointerEvent, args: typeof Args.Type): Pressed => {
    const leading = Math.abs(event.clientX - down.clientX) >= Math.abs(event.clientY - down.clientY) ? 'inline' : 'block';
    const window = Duration.toMillis(args.velocityWindow ?? Duration.millis(100));
    return {
        down,
        along: along ?? (args.axis === 'dominant' && hasMoved(down, event) ? leading : undefined),
        recent: Array.append(
            recent.filter(({ timeStamp }) => event.timeStamp - timeStamp <= window),
            event,
        ),
    };
};

// --- [STEPS]

const start = (node: Element, down: PointerEvent) => {
    const press = { down, recent: Array.of(down) };
    return { state: Press.Moving(press), emit: [Event.Started(sampleDrag(node, press))] };
};

const stop = (press: Press, reason: 'interrupted' | 'blur' | 'disabled') => ({ state: idle, emit: Press.$is('Moving')(press) ? [Event.Cancelled({ reason })] : [] });

const lose = (reason: 'interrupted' | 'blur') => (press: Press) => ('down' in press ? stop(press, reason) : undefined);

const interrupt = (press: Press, event: PointerEvent) => (isSamePointer(press, event) ? stop(press, 'interrupted') : undefined);

const settle = (press: Press) => (Press.$is('Released')(press) ? { state: Press.Idle({ last: press.last, over: false }) } : undefined);

const preventDefault = (press: Press) => ('down' in press ? { state: press, consume: true } : undefined);

const followsRelease = ({ button }: PointerEvent, event: MouseEvent): boolean => event.button === button && (event.type === 'contextmenu' || event.detail > 0);

const afterRelease = (press: Press, event: MouseEvent) => (Press.$is('Released')(press) && followsRelease(press.last, event) ? { state: press, consume: true } : undefined);

const pressDown = (node: Element, press: Press, event: PointerEvent, args: typeof Args.Type) => {
    const { button = 0, hold, handle, ignore, disabled } = args;
    const waiting = isTouchHold(event, args);
    const begins = disabled !== true && !('down' in press) && event.button === button && event.isPrimary && !isVirtualPress(event) && (handle === undefined || within(node, event, handle)) && (ignore === undefined || !within(node, event, ignore));
    const down = thresholdOf(args, event) === 0 && !waiting ? start(node, event) : { state: Press.Down({ down: event, recent: Array.of(event) }), after: waiting ? hold : undefined };
    return begins ? down : undefined;
};

const drag = (node: Element, press: Extract<Press, Pressed>, event: PointerEvent, args: typeof Args.Type) => {
    const { clientX, clientY, width, height } = press.down;
    const inline = Math.abs(event.clientX - clientX);
    const block = Math.abs(event.clientY - clientY);
    const waiting = Press.$is('Down')(press) && isTouchHold(press.down, args);
    const strays = waiting && (inline * 2 > width || block * 2 > height);
    const travelled = { inline, block, dominant: Math.hypot(inline, block) }[axisOf(args, event.pointerType) ?? 'dominant'];
    const begins = Press.$is('Down')(press) && !waiting && travelled >= thresholdOf(args, press.down);
    const next = follow(press, event, args);
    const reports = [...(begins ? start(node, press.down).emit : []), ...((begins || Press.$is('Moving')(press)) && hasMoved(lastOf(press), event) ? [Event.Moved(sampleDrag(node, next))] : [])];
    const resting = { ...press, recent: next.recent };
    return event.buttons === 0 || strays ? stop(press, 'interrupted') : { state: begins || Press.$is('Moving')(press) ? Press.Moving(next) : resting, emit: reports };
};

const hoverOver = (node: Element, press: Press, event: PointerEvent, { hover, disabled }: typeof Args.Type) => {
    const inside = hasMoved(lastOf(press), event) && event.composedPath().includes(node);
    return hover === true && disabled !== true && event.pointerType !== 'touch' && !('down' in press) ? { state: Press.Idle({ last: event, over: inside || (Press.$is('Idle')(press) && press.over) }), emit: inside ? [Event.Hovered(sample(node, event))] : [] } : undefined;
};

const exit = (press: Press, event: PointerEvent, { hover }: typeof Args.Type) => {
    const released = Press.$is('Released')(press);
    return hover === true && (released || (Press.$is('Idle')(press) && press.over)) ? { state: released ? press : Press.Idle({ last: event, over: false }), emit: [Event.Exited()] } : undefined;
};

const release = (node: Element, press: Press, event: PointerEvent, args: typeof Args.Type) => (isSamePointer(press, event) ? { state: Press.$is('Down')(press) ? idle : Press.Released({ last: event }), emit: Press.$is('Moving')(press) ? [Event.Ended(sampleDrag(node, follow(press, event, args)))] : [] } : undefined);

const escape = (press: Press, key: string) => (Press.$is('Moving')(press) && key === 'Escape' ? { state: Press.Escaped(press), emit: [Event.Cancelled({ reason: 'escape' })], consume: true } : undefined);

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
                        pointermove: (press, event, now) => (isSamePointer(press, event) ? drag(node, press, event, now) : hoverOver(node, press, event, now)),
                        pointerup: (press, event, now) => release(node, press, event, now),
                        keydown: (press, { key }) => escape(press, key),
                        dragstart: preventDefault,
                        selectstart: preventDefault,
                        contextmenu: (press, event, now) => ('down' in press && (press.down.button === 2 || isTouchHold(press.down, now)) ? { state: press, consume: true } : afterRelease(press, event)),
                        click: afterRelease,
                        auxclick: afterRelease,
                        visibilitychange: (press) => (node.ownerDocument.hidden ? lose('interrupted')(press) : undefined),
                        fullscreenchange: lose('interrupted'),
                    },
                    { capture: true },
                ],
                [node, { pointerdown: (press, event, now) => pressDown(node, press, event, now), pointerleave: exit }],
                [node, { touchmove: (press, { cancelable }, now) => (Press.$is('Moving')(press) && cancelable && isTouchHold(press.down, now) ? preventDefault(press) : undefined) }, { passive: false }],
                [node.ownerDocument.defaultView ?? globalThis.window, { blur: lose('blur') }],
            ],
            onFlush: (press, { disabled }) => (disabled === true && 'down' in press ? stop(press, 'disabled') : undefined),
            onElapsed: (press, now) => (Press.$is('Down')(press) && isTouchHold(press.down, now) ? start(node, press.down) : undefined),
            clear: () => {
                node.style.removeProperty('touch-action');
            },
            draw: (press, before, now) => {
                const [captured, freed] = [press, before].map((state) => (Press.$is('Moving')(state) ? state.down.pointerId : undefined));
                node.style.setProperty('touch-action', now.disabled === true || now.hold !== undefined ? null : touchAction(now));
                node.toggleAttribute('data-dragging', captured !== undefined);
                UndefinedOr.map(captured !== freed && freed !== undefined && node.hasPointerCapture(freed) ? freed : undefined, (id) => node.releasePointerCapture(id));
                UndefinedOr.map(captured === freed ? undefined : captured, (id) => node.setPointerCapture(id));
            },
        },
        args,
        changes,
    );

const Move = Object.assign(Mount.makeStream('Move', { args: Args }, stream), { Args, Event, stream, followsRelease });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Move };
