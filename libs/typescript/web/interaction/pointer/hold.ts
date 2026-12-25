import { Data, Duration, Effect, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Move } from '#/pointer/move';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ delay: Schema.optional(Schema.Duration), every: Schema.optional(Schema.Duration), slop: Schema.optional(Schema.Finite), pointerTypes: Schema.String.pipe(Schema.Array, Schema.optional) });

const Event = UiSchema.TaggedEnum({ Started: { pointerType: Schema.String }, Held: { count: Schema.Int }, Ended: {}, Cancelled: {} });

type Press = Data.TaggedEnum<{ readonly Idle: object; readonly Down: { readonly down: PointerEvent; readonly count: number }; readonly Released: { readonly last: PointerEvent } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Press = Data.taggedEnum<Press>();

const idle = Press.Idle();

const quiet = ['user-select', '-webkit-user-select', '-webkit-touch-callout'];

const owns = (press: Press, { pointerId }: PointerEvent): press is Extract<Press, { readonly _tag: 'Down' }> => Press.$is('Down')(press) && press.down.pointerId === pointerId;

const cancel = (press: Press, event: PointerEvent) => (owns(press, event) ? { state: idle, emit: [Event.Cancelled()] } : undefined);

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> =>
    track<typeof Args.Type, Press, typeof Event.Type>(
        {
            initial: idle,
            listeners: [
                [
                    node,
                    {
                        pointerdown: (_, event, { delay = Duration.millis(500), pointerTypes }) =>
                            event.button === 0 && event.isPrimary && (pointerTypes?.includes(event.pointerType) ?? true) ? { state: Press.Down({ down: event, count: 0 }), emit: [Event.Started({ pointerType: event.pointerType })], after: delay } : undefined,
                        pointerleave: cancel,
                    },
                    { capture: true },
                ],
                [
                    node.ownerDocument,
                    {
                        pointerdown: (press) => (Press.$is('Released')(press) ? { state: idle } : undefined),
                        pointercancel: cancel,
                        pointermove: (press, event, { slop = 8 }) => (owns(press, event) && press.count === 0 && Math.hypot(event.clientX - press.down.clientX, event.clientY - press.down.clientY) > slop ? cancel(press, event) : undefined),
                        pointerup: (press, event) => (owns(press, event) ? { state: press.count > 0 ? Press.Released({ last: event }) : idle, emit: [Event.Ended()] } : undefined),
                        click: (press, event) => (Press.$is('Released')(press) && Move.followsRelease(press.last, event) ? { state: press, consume: true } : undefined),
                        contextmenu: (press) => (Press.$is('Down')(press) ? { state: press, consume: true } : undefined),
                    },
                    { capture: true },
                ],
            ],
            onElapsed: (press, { every }) => (Press.$is('Down')(press) ? { state: Press.Down({ ...press, count: press.count + 1 }), emit: [Event.Held({ count: press.count + 1 })], after: every } : undefined),
            draw: (press, before) => {
                const begins = press !== before && Press.$is('Down')(press) && press.count === 1 && press.down.pointerType === 'touch';
                quiet.forEach((name) => node.style.setProperty(name, 'none'));
                node.toggleAttribute('data-held', Press.$is('Down')(press) && press.count > 0);
                (begins ? node : undefined)?.focus({ preventScroll: true });
            },
        },
        args,
        changes,
    ).pipe(
        Stream.ensuring(
            Effect.sync(() =>
                quiet.forEach((name) => {
                    node.style.removeProperty(name);
                }),
            ),
        ),
    );

const Hold = Object.assign(Mount.makeStream('Hold', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Hold };
