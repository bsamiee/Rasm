import { Array, Data, Duration, Number, type Record, Schema, type Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { CoordinateSpace } from '#/coordinate-space';
import { isVirtualPress } from '#/pointer/virtual-press';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const shake: Record.ReadonlyRecord<string, number> = { mouse: 4, pen: 8, touch: 8 };

const unselectable = ['user-select', '-webkit-user-select'];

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
    grip: Schema.optional(Schema.String),
    pinch: Schema.optional(Schema.Boolean),
    velocityWindow: Schema.optional(Schema.Duration),
    handle: Schema.optional(Schema.String),
    ignore: Schema.optional(Schema.String),
    hover: Schema.optional(Schema.Boolean),
    disabled: Schema.optional(Schema.Boolean),
});

interface Pressed {
    readonly space: CoordinateSpace;
    readonly down: PointerEvent;
    readonly waits: boolean;
    readonly recent: Array.NonEmptyReadonlyArray<PointerEvent>;
    readonly along?: typeof Axis.Type | undefined;
}

type Press = Data.TaggedEnum<{ readonly Idle: { readonly last?: PointerEvent; readonly over: boolean; readonly space?: CoordinateSpace }; readonly Down: Pressed; readonly Moving: Pressed; readonly Escaped: Pressed; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle({ over: false });

const lastOf = (press: Press): PointerEvent | undefined => ('recent' in press ? Array.lastNonEmpty(press.recent) : press.last);

const hasMoved = (last: PointerEvent | undefined, { clientX, clientY }: PointerEvent): boolean => last !== undefined && (last.clientX !== clientX || last.clientY !== clientY);

const isSamePointer = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, Pressed> => 'down' in press && press.down.pointerId === pointerId;

const within = (node: Element, event: globalThis.Event, selector: string) => {
    const path = event.composedPath();
    return path.slice(0, path.indexOf(node) + 1).some((element) => element instanceof Element && element.matches(selector));
};

const isTouchHold = ({ pointerType }: PointerEvent, { hold }: typeof Args.Type) => hold !== undefined && pointerType === 'touch';

const isMirrored = (node: Element) => getComputedStyle(node).direction === 'rtl';

const axisOf = ({ axis }: typeof Args.Type, pointerType: string) => {
    const bound = pointerType === 'touch' && typeof axis === 'object' ? axis.touch : undefined;
    return typeof axis === 'string' ? axis : bound;
};

const thresholdOf = ({ threshold }: typeof Args.Type, { pointerType }: PointerEvent): number => threshold ?? shake[pointerType] ?? 0;

const touchAction = (args: typeof Args.Type): string => Array.match([...pans[axisOf(args, 'touch') ?? 'dominant'], ...(args.pinch === false ? [] : ['pinch-zoom'])], { onEmpty: () => 'none', onNonEmpty: Array.join(' ') });

// --- [FACTS]

const sample = (node: HTMLElement, space: CoordinateSpace, event: PointerEvent) => {
    const { clientX, clientY } = event;
    const { clientWidth, clientHeight } = node;
    const { x, y } = space.fromClient().transformPoint({ x: clientX, y: clientY });
    const share = (distance: number, extent: number) => (extent === 0 ? 0 : Number.clamp(distance / extent, { minimum: 0, maximum: 1 }));
    return { time: event.timeStamp, x: clientX, y: clientY, local: { x, y }, fraction: { inline: share(isMirrored(node) ? clientWidth - x : x, clientWidth), block: share(y, clientHeight) }, pointerType: event.pointerType, shift: event.shiftKey, alt: event.altKey, ctrl: event.ctrlKey, meta: event.metaKey };
};

const travel = (node: HTMLElement, space: CoordinateSpace, from: PointerEvent, to: PointerEvent): typeof Place.Type => {
    const { x, y } = space.fromClient().transformPoint({ x: to.clientX - from.clientX, y: to.clientY - from.clientY, w: 0 });
    return { inline: x * (isMirrored(node) ? -1 : 1), block: y };
};

const sampleDrag = (node: HTMLElement, { space, down, recent, along }: Pressed) => {
    const last = Array.lastNonEmpty(recent);
    const oldest = Array.headNonEmpty(recent);
    const seconds = (last.timeStamp - oldest.timeStamp) / 1000;
    const kept = ({ inline, block }: typeof Place.Type) => ({ inline: along === 'block' ? 0 : inline, block: along === 'inline' ? 0 : block });
    const passed = travel(node, space, oldest, last);
    return { ...sample(node, space, last), offset: kept(travel(node, space, down, last)), velocity: kept(seconds > 0 ? { inline: passed.inline / seconds, block: passed.block / seconds } : { inline: 0, block: 0 }) };
};

const follow = (node: HTMLElement, press: Pressed, event: PointerEvent, args: typeof Args.Type): Pressed => {
    const { space, down, recent, along } = press;
    const { inline, block } = travel(node, space, down, event);
    const leading = Math.abs(inline) >= Math.abs(block) ? 'inline' : 'block';
    const window = Duration.toMillis(args.velocityWindow ?? Duration.millis(100));
    return {
        ...press,
        along: along ?? (args.axis === 'dominant' && hasMoved(down, event) ? leading : undefined),
        recent: Array.append(
            recent.filter(({ timeStamp }) => event.timeStamp - timeStamp <= window),
            event,
        ),
    };
};

// --- [STEPS]

const start = (node: HTMLElement, pressed: Pressed) => {
    const press = { ...pressed, recent: Array.of(pressed.down) };
    return { state: Press.Moving(press), emit: [Event.Started(sampleDrag(node, press))] };
};

const stop = (press: Press, reason: 'interrupted' | 'blur' | 'disabled') => ({ state: idle, emit: Press.$is('Moving')(press) ? [Event.Cancelled({ reason })] : [] });

const lose = (reason: 'interrupted' | 'blur') => (press: Press) => ('down' in press ? stop(press, reason) : undefined);

const interrupt = (press: Press, event: PointerEvent) => (isSamePointer(press, event) ? stop(press, 'interrupted') : undefined);

const settle = (press: Press) => (Press.$is('Released')(press) ? { state: Press.Idle({ last: press.last, over: false }) } : undefined);

const preventDefault = (press: Press) => ('down' in press ? { state: press, consume: true } : undefined);

const followsRelease = ({ button }: PointerEvent, event: MouseEvent): boolean => event.button === button && (event.type === 'contextmenu' || event.detail > 0);

const afterRelease = (press: Press, event: MouseEvent) => (Press.$is('Released')(press) && followsRelease(press.last, event) ? { state: press, consume: true } : undefined);

const pressDown = (node: HTMLElement, press: Press, event: PointerEvent, args: typeof Args.Type) => {
    const { button = 0, hold, grip, handle, ignore, disabled } = args;
    const waits = isTouchHold(event, args) && (grip === undefined || !within(node, event, grip));
    const begins = disabled !== true && !('down' in press) && event.button === button && event.isPrimary && !isVirtualPress(event) && (handle === undefined || within(node, event, handle)) && (ignore === undefined || !within(node, event, ignore));
    const down = () => {
        const pressed = { space: new CoordinateSpace(node), down: event, waits, recent: Array.of(event) };
        return thresholdOf(args, event) === 0 && !waits ? start(node, pressed) : { state: Press.Down(pressed), after: waits ? hold : undefined };
    };
    return begins ? down() : undefined;
};

const drag = (node: HTMLElement, press: Extract<Press, Pressed>, event: PointerEvent, args: typeof Args.Type) => {
    const { clientX, clientY, width, height } = press.down;
    const x = Math.abs(event.clientX - clientX);
    const y = Math.abs(event.clientY - clientY);
    const own = travel(node, press.space, press.down, event);
    const shown = Math.hypot(x, y) / (Math.hypot(own.inline, own.block) || 1);
    const waiting = Press.$is('Down')(press) && press.waits;
    const strays = waiting && (x * 2 > width || y * 2 > height);
    const travelled = { inline: Math.abs(own.inline) * shown, block: Math.abs(own.block) * shown, dominant: Math.hypot(x, y) }[axisOf(args, event.pointerType) ?? 'dominant'];
    const begins = Press.$is('Down')(press) && !waiting && travelled >= thresholdOf(args, press.down);
    const next = follow(node, press, event, args);
    const reports = [...(begins ? start(node, press).emit : []), ...((begins || Press.$is('Moving')(press)) && hasMoved(lastOf(press), event) ? [Event.Moved(sampleDrag(node, next))] : [])];
    const resting = { ...press, recent: next.recent };
    return event.buttons === 0 || strays ? stop(press, 'interrupted') : { state: begins || Press.$is('Moving')(press) ? Press.Moving(next) : resting, emit: reports };
};

const hoverOver = (node: HTMLElement, press: Press, event: PointerEvent, { hover, disabled }: typeof Args.Type) => {
    const watches = hover === true && disabled !== true && event.pointerType !== 'touch' && !('down' in press);
    const inside = watches && hasMoved(lastOf(press), event) && event.composedPath().includes(node);
    const held = Press.$is('Idle')(press) ? press : idle;
    const space = inside ? (held.space ?? new CoordinateSpace(node)) : undefined;
    const entered = space === undefined ? held : { over: true, space };
    return watches ? { state: Press.Idle({ ...entered, last: event }), emit: space === undefined ? [] : [Event.Hovered(sample(node, space, event))] } : undefined;
};

const exit = (press: Press, event: PointerEvent, { hover }: typeof Args.Type) => {
    const released = Press.$is('Released')(press);
    return hover === true && (released || (Press.$is('Idle')(press) && press.over)) ? { state: released ? press : Press.Idle({ last: event, over: false }), emit: [Event.Exited()] } : undefined;
};

const release = (node: HTMLElement, press: Press, event: PointerEvent, args: typeof Args.Type) =>
    isSamePointer(press, event) ? { state: Press.$is('Down')(press) ? idle : Press.Released({ last: event }), emit: Press.$is('Moving')(press) ? [Event.Ended(sampleDrag(node, follow(node, press, event, args)))] : [] } : undefined;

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
                [node, { touchmove: (press, { cancelable }, now) => ('down' in press && cancelable && isTouchHold(press.down, now) && !(Press.$is('Down')(press) && press.waits) ? preventDefault(press) : undefined) }, { passive: false }],
                [node.ownerDocument.defaultView ?? globalThis.window, { blur: lose('blur') }],
            ],
            onFlush: (press, { disabled }) => (disabled === true && 'down' in press ? stop(press, 'disabled') : undefined),
            onElapsed: (press) => (Press.$is('Down')(press) && press.waits ? start(node, press) : undefined),
            clear: () => {
                [...unselectable, 'touch-action'].forEach((name) => {
                    node.style.removeProperty(name);
                });
            },
            draw: (press, before, now) => {
                const [captured, freed] = [press, before].map((state) => (Press.$is('Moving')(state) ? state.down.pointerId : undefined));
                node.style.setProperty('touch-action', now.disabled === true || now.hold !== undefined ? null : touchAction(now));
                unselectable.forEach((name) => {
                    node.style.setProperty(name, 'down' in press ? 'none' : null);
                });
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
