import { Array, Data, Duration, Number, type Record, Schema, type Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Box } from '#/box';
import { CoordinateSpace } from '#/coordinate-space';
import { Point } from '#/point';
import { isVirtualPress } from '#/pointer/virtual-press';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const shake: Record.ReadonlyRecord<string, number> = { mouse: 4, pen: 8, touch: 8 };

const pans = { inline: ['pan-y'], block: ['pan-x'], dominant: [] };

// --- [TYPES] ---------------------------------------------------------------------------

const { Axis } = Box;

const Place = Schema.Struct(Struct.Record(Axis.literals, Schema.Finite));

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
    readonly lockedAxis?: typeof Axis.Type | undefined;
}

type Press = Data.TaggedEnum<{ readonly Idle: { readonly last?: PointerEvent; readonly over: boolean; readonly space?: CoordinateSpace }; readonly Down: Pressed; readonly Moving: Pressed; readonly Escaped: Pressed; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle({ over: false });

const lastOf = (press: Press): PointerEvent | undefined => ('recent' in press ? Array.lastNonEmpty(press.recent) : press.last);

const hasMoved = (last: PointerEvent | undefined, { clientX, clientY }: PointerEvent): boolean => last !== undefined && (last.clientX !== clientX || last.clientY !== clientY);

const isSamePointer = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, Pressed> => 'down' in press && press.down.pointerId === pointerId;

const isInside = (node: Element, event: globalThis.Event, selector: string) => {
    const path = event.composedPath();
    return path.slice(0, path.indexOf(node) + 1).some((element) => element instanceof Element && element.matches(selector));
};

const canStart = (node: HTMLElement, event: PointerEvent, { handle, ignore, button = 0, disabled }: Pick<typeof Args.Type, 'handle' | 'ignore' | 'button' | 'disabled'>) =>
    disabled !== true && event.button === button && (handle === undefined || isInside(node, event, handle)) && (ignore === undefined || !isInside(node, event, ignore));

const isTouchHold = ({ pointerType }: PointerEvent, { hold }: typeof Args.Type) => hold !== undefined && pointerType === 'touch';

const axisOf = ({ axis }: Pick<typeof Args.Type, 'axis'>, pointerType: string) => {
    const bound = pointerType === 'touch' && typeof axis === 'object' ? axis.touch : undefined;
    return typeof axis === 'string' ? axis : bound;
};

const thresholdOf = ({ threshold }: typeof Args.Type, { pointerType }: PointerEvent): number => threshold ?? shake[pointerType] ?? 0;

const touchAction = (args: Pick<typeof Args.Type, 'axis' | 'pinch'>): string => Array.match([...pans[axisOf(args, 'touch') ?? 'dominant'], ...(args.pinch === false ? [] : ['pinch-zoom'])], { onEmpty: () => 'none', onNonEmpty: Array.join(' ') });

// --- [FACTS]

const measure = (node: HTMLElement, space: CoordinateSpace) => {
    const map = space.fromClient();
    const mirrored = getComputedStyle(node).direction === 'rtl';
    const share = (distance: number, extent: number) => (extent === 0 ? 0 : Number.clamp(distance / extent, { minimum: 0, maximum: 1 }));
    return {
        sample: ({ clientX, clientY, timeStamp, pointerType, shiftKey, altKey, ctrlKey, metaKey }: PointerEvent) => {
            const { clientWidth, clientHeight } = node;
            const { x, y } = map.transformPoint({ x: clientX, y: clientY });
            return { time: timeStamp, x: clientX, y: clientY, local: { x, y }, fraction: { inline: share(mirrored ? clientWidth - x : x, clientWidth), block: share(y, clientHeight) }, pointerType, shift: shiftKey, alt: altKey, ctrl: ctrlKey, meta: metaKey };
        },
        travel: (from: PointerEvent, to: PointerEvent) => {
            const { x, y } = map.transformPoint({ x: to.clientX - from.clientX, y: to.clientY - from.clientY, w: 0 });
            return { inline: mirrored ? -x : x, block: y };
        },
    };
};

const sampleDrag = ({ sample, travel }: ReturnType<typeof measure>, { down, recent, lockedAxis }: Pressed) => {
    const last = Array.lastNonEmpty(recent);
    const oldest = Array.headNonEmpty(recent);
    const seconds = Duration.toSeconds(last.timeStamp - oldest.timeStamp);
    const restrictToAxis = ({ inline, block }: typeof Place.Type) => ({ inline: lockedAxis === 'block' ? 0 : inline, block: lockedAxis === 'inline' ? 0 : block });
    const passed = travel(oldest, last);
    return { ...sample(last), offset: restrictToAxis(travel(down, last)), velocity: restrictToAxis(seconds > 0 ? { inline: passed.inline / seconds, block: passed.block / seconds } : { inline: 0, block: 0 }) };
};

const follow = (press: Pressed, event: PointerEvent, args: typeof Args.Type, { inline, block }: typeof Place.Type): Pressed => {
    const { down, recent, lockedAxis } = press;
    const leading = Math.abs(inline) >= Math.abs(block) ? 'inline' : 'block';
    const window = Duration.toMillis(args.velocityWindow ?? 100);
    return {
        ...press,
        lockedAxis: lockedAxis ?? (args.axis === 'dominant' && hasMoved(down, event) ? leading : undefined),
        recent: Array.append(
            recent.filter(({ timeStamp }) => event.timeStamp - timeStamp <= window),
            event,
        ),
    };
};

// --- [STEPS]

const start = (reading: ReturnType<typeof measure>, pressed: Pressed) => {
    const press = { ...pressed, recent: Array.of(pressed.down) };
    return { state: Press.Moving(press), emit: [Event.Started(sampleDrag(reading, press))] };
};

const stop = (press: Press, reason: typeof Event.cases.Cancelled.fields.reason.Type) => ({ state: idle, emit: Press.$is('Moving')(press) ? [Event.Cancelled({ reason })] : [] });

const lose = (reason: typeof Event.cases.Cancelled.fields.reason.Type) => (press: Press) => ('down' in press ? stop(press, reason) : undefined);

const interrupt = (press: Press, event: PointerEvent) => (isSamePointer(press, event) ? stop(press, 'interrupted') : undefined);

const settle = (press: Press) => (Press.$is('Released')(press) ? { state: Press.Idle({ last: press.last, over: false }) } : undefined);

const preventDefault = (press: Press) => ('down' in press ? { state: press, consume: true } : undefined);

const followsRelease = ({ button }: PointerEvent, event: MouseEvent): boolean => event.button === button && (event.type === 'contextmenu' || event.detail > 0);

const afterRelease = <State extends { readonly _tag: string; readonly last?: PointerEvent }>(state: State, event: MouseEvent) => (state._tag === 'Released' && state.last !== undefined && followsRelease(state.last, event) ? { state, consume: true } : undefined);

const capture = (node: HTMLElement, next: number | undefined, previous: number | undefined) => {
    UndefinedOr.map(next !== previous && previous !== undefined && node.hasPointerCapture(previous) ? previous : undefined, (id) => node.releasePointerCapture(id));
    UndefinedOr.map(next === previous ? undefined : next, (id) => node.setPointerCapture(id));
};

const pressDown = (node: HTMLElement, press: Press, event: PointerEvent, args: typeof Args.Type) => {
    const { hold, grip } = args;
    const waits = isTouchHold(event, args) && (grip === undefined || !isInside(node, event, grip));
    const begins = !('down' in press) && event.isPrimary && !isVirtualPress(event) && canStart(node, event, args);
    const down = () => {
        const pressed = { space: new CoordinateSpace(node), down: event, waits, recent: Array.of(event) };
        return thresholdOf(args, event) === 0 && !waits ? start(measure(node, pressed.space), pressed) : { state: Press.Down(pressed), after: waits ? hold : undefined };
    };
    return begins ? down() : undefined;
};

const drag = (node: HTMLElement, press: Extract<Press, Pressed>, event: PointerEvent, args: typeof Args.Type) => {
    const { clientX, clientY, width, height } = press.down;
    const x = Math.abs(event.clientX - clientX);
    const y = Math.abs(event.clientY - clientY);
    const reading = measure(node, press.space);
    const own = reading.travel(press.down, event);
    const dominant = Math.hypot(x, y);
    const screenScale = dominant / (Math.hypot(own.inline, own.block) || 1);
    const waiting = Press.$is('Down')(press) && press.waits;
    const strays = waiting && (x * 2 > width || y * 2 > height);
    const travelled = { inline: Math.abs(own.inline) * screenScale, block: Math.abs(own.block) * screenScale, dominant }[axisOf(args, event.pointerType) ?? 'dominant'];
    const begins = Press.$is('Down')(press) && !waiting && travelled >= thresholdOf(args, press.down);
    const next = follow(press, event, args, own);
    const moving = begins || Press.$is('Moving')(press);
    const reports = [...(begins ? start(reading, press).emit : []), ...(moving && hasMoved(lastOf(press), event) ? [Event.Moved(sampleDrag(reading, next))] : [])];
    const resting = { ...press, recent: next.recent };
    return event.buttons === 0 || strays ? stop(press, 'interrupted') : { state: moving ? Press.Moving(next) : resting, emit: reports };
};

const hoverOver = (node: HTMLElement, press: Press, event: PointerEvent, { hover, disabled }: typeof Args.Type) => {
    const watches = hover === true && disabled !== true && event.pointerType !== 'touch' && !('down' in press);
    const inside = watches && hasMoved(lastOf(press), event) && event.composedPath().includes(node);
    const idlePress = Press.$is('Idle')(press) ? press : idle;
    const space = inside ? (idlePress.space ?? new CoordinateSpace(node)) : undefined;
    const entered = space === undefined ? idlePress : { over: true, space };
    return watches ? { state: Press.Idle({ ...entered, last: event }), emit: space === undefined ? [] : [Event.Hovered(measure(node, space).sample(event))] } : undefined;
};

const exit = (press: Press, event: PointerEvent, { hover }: typeof Args.Type) => {
    const released = Press.$is('Released')(press);
    return hover === true && (released || (Press.$is('Idle')(press) && press.over)) ? { state: released ? press : Press.Idle({ last: event, over: false }), emit: [Event.Exited()] } : undefined;
};

const ended = (node: HTMLElement, press: Pressed, event: PointerEvent, args: typeof Args.Type) => {
    const reading = measure(node, press.space);
    return Event.Ended(sampleDrag(reading, follow(press, event, args, reading.travel(press.down, event))));
};

const release = (node: HTMLElement, press: Press, event: PointerEvent, args: typeof Args.Type) => (isSamePointer(press, event) ? { state: Press.$is('Down')(press) ? idle : Press.Released({ last: event }), emit: Press.$is('Moving')(press) ? [ended(node, press, event, args)] : [] } : undefined);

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
            onElapsed: (press) => (Press.$is('Down')(press) && press.waits ? start(measure(node, press.space), press) : undefined),
            clear: () => {
                ['-moz-user-select', 'touch-action'].forEach((name) => {
                    node.style.removeProperty(name);
                });
            },
            draw: (press, before, now) => {
                const [captured, freed] = [press, before].map((state) => (Press.$is('Moving')(state) ? state.down.pointerId : undefined));
                node.style.setProperty('touch-action', now.disabled === true || now.hold !== undefined ? null : touchAction(now));
                node.style.setProperty('-moz-user-select', 'down' in press ? 'none' : null);
                node.toggleAttribute('data-dragging', captured !== undefined);
                capture(node, captured, freed);
            },
        },
        args,
        changes,
    );

const Move = Object.assign(Mount.makeStream('Move', { args: Args }, stream), { Args, Event, stream, canStart, followsRelease, afterRelease, capture, touchAction });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Move };
