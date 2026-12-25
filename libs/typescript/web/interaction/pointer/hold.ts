import { Data, Duration, Schema, type Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { CoordinateSpace } from '#/coordinate-space';
import { Move } from '#/pointer/move';
import { isVirtualPress } from '#/pointer/virtual-press';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const wait = Duration.millis(500);

const suppressedProperties = ['user-select', '-webkit-user-select', '-webkit-touch-callout'];

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface HTMLElementEventMap {
        readonly visibilitychange: globalThis.Event;
        readonly webkitmouseforcewillbegin: MouseEvent;
        readonly webkitmouseforcedown: MouseEvent;
    }
}

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Args = Schema.Struct({ button: Schema.optional(Schema.Int), delay: Schema.optional(Schema.Duration), every: Schema.optional(Schema.Duration), slop: Schema.optional(Schema.Finite), pointerTypes: Schema.String.pipe(Schema.Array, Schema.optional), disabled: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Started: { pointerType: Schema.String, local: Point }, Held: { count: Schema.Int }, Ended: {}, Cancelled: {} });

type Press = Data.TaggedEnum<{ readonly Idle: object; readonly Down: { readonly down: PointerEvent | KeyboardEvent; readonly local: typeof Point.Type; readonly count: number }; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle();

const isDown = Press.$is('Down');

const buttonOf = ({ down }: Extract<Press, { readonly _tag: 'Down' }>) => (down instanceof PointerEvent ? down.button : 0);

const isSamePointer = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, { readonly _tag: 'Down' }> => isDown(press) && press.down instanceof PointerEvent && press.down.pointerId === pointerId;

const placeOf = (node: HTMLElement, { clientX, clientY }: PointerEvent): typeof Point.Type => {
    const { x, y } = new CoordinateSpace(node).fromClient().transformPoint({ x: clientX, y: clientY });
    return { x, y };
};

const begin = (down: PointerEvent | KeyboardEvent, local: typeof Point.Type, { delay = wait }: typeof Args.Type) => ({ state: Press.Down({ down, local, count: 0 }), emit: [Event.Started({ pointerType: down instanceof PointerEvent ? down.pointerType : '', local })], after: delay });

const end = (press: Press) => (isDown(press) ? { state: idle, emit: [Event.Cancelled()] } : undefined);

const cancel = (press: Press, event: PointerEvent) => (isSamePointer(press, event) ? end(press) : undefined);

const hold = (press: Press, { every }: typeof Args.Type) => (isDown(press) && (press.count === 0 || every !== undefined) ? { state: Press.Down({ ...press, count: press.count + 1 }), emit: [Event.Held({ count: press.count + 1 })], after: every } : undefined);

const follow = (press: Press, event: MouseEvent) => (Press.$is('Released')(press) && Move.followsRelease(press.last, event) ? { state: press, consume: true } : undefined);

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const isTarget = (event: globalThis.Event) => event.composedPath()[0] === node;
    return track<typeof Args.Type, Press, typeof Event.Type>(
        {
            initial: idle,
            listeners: [
                [
                    node,
                    {
                        pointerdown: (_, event, now) => (now.disabled !== true && event.button === (now.button ?? 0) && event.isPrimary && !isVirtualPress(event) && (now.pointerTypes?.includes(event.pointerType) ?? true) ? begin(event, placeOf(node, event), now) : undefined),
                        pointerleave: (press, event) => (isTarget(event) ? cancel(press, event) : undefined),
                        keydown: (press, event, now) => (now.disabled !== true && (now.button ?? 0) === 0 && event.key === ' ' && !event.repeat && isTarget(event) && !isDown(press) ? begin(event, { x: node.clientWidth / 2, y: node.clientHeight / 2 }, now) : undefined),
                        focusout: (press) => (isDown(press) && press.down instanceof KeyboardEvent ? end(press) : undefined),
                        webkitmouseforcewillbegin: (press) => (isDown(press) ? { state: press, consume: true } : undefined),
                        webkitmouseforcedown: (press, _, now) => (isDown(press) && press.count === 0 ? hold(press, now) : undefined),
                    },
                    { capture: true },
                ],
                [
                    node.ownerDocument,
                    {
                        pointerdown: (press) => (Press.$is('Released')(press) ? { state: idle } : undefined),
                        pointercancel: cancel,
                        pointermove: (press, event, { slop = 8 }) => (isSamePointer(press, event) && press.down instanceof PointerEvent && press.count === 0 && Math.hypot(event.clientX - press.down.clientX, event.clientY - press.down.clientY) > slop ? end(press) : undefined),
                        pointerup: (press, event) => (isSamePointer(press, event) ? { state: press.count > 0 ? Press.Released({ last: event }) : idle, emit: [Event.Ended()] } : undefined),
                        keyup: (press, { key }) => (key === ' ' && isDown(press) && press.down instanceof KeyboardEvent ? { state: idle, emit: [Event.Ended()], consume: press.count > 0 } : undefined),
                        mousedown: (press, { button }) => (isDown(press) && button !== 0 && buttonOf(press) === button ? { state: press, consume: true } : undefined),
                        click: follow,
                        auxclick: follow,
                        contextmenu: (press, event) => (isDown(press) ? { state: press, consume: true } : follow(press, event)),
                        visibilitychange: end,
                        fullscreenchange: end,
                    },
                    { capture: true },
                ],
                [node.ownerDocument.defaultView ?? globalThis.window, { blur: end }],
            ],
            onElapsed: hold,
            onFlush: (press, { disabled }) => (disabled === true ? end(press) : undefined),
            draw: (press, before, { delay = wait }) => {
                const down = isDown(press) ? press : undefined;
                const touched = press !== before && down?.count === 1 && down.down instanceof PointerEvent && down.down.pointerType === 'touch';
                suppressedProperties.forEach((name) => node.style.setProperty(name, 'none'));
                node.style.setProperty('--hold-delay', `${Duration.toMillis(delay)}ms`);
                node.style.setProperty('--hold-x', down === undefined ? null : `${down.local.x}px`);
                node.style.setProperty('--hold-y', down === undefined ? null : `${down.local.y}px`);
                node.toggleAttribute('data-pressing', down !== undefined);
                node.toggleAttribute('data-held', (down?.count ?? 0) > 0);
                (touched ? node : undefined)?.focus({ preventScroll: true });
            },
            clear: () => {
                [...suppressedProperties, '--hold-delay'].forEach((name) => {
                    node.style.removeProperty(name);
                });
            },
        },
        args,
        changes,
    );
};

const Hold = Object.assign(Mount.makeStream('Hold', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hold };
