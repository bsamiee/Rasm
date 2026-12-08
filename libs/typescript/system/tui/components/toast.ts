import { OpenTui } from '@effect/ui-opentui';
import { TextAttributes } from '@opentui/core';
import { Duration, Effect, Option, Schema, Stream } from 'effect';
import { Atom } from 'effect/reactivity';
import { Subscription, UiAtom, UiSchema } from 'effect/ui';
import { Theme } from '#/theme';

// --- [MODELS] --------------------------------------------------------------------------

class Toast extends Schema.Opaque<Toast>()(Schema.Struct({ id: Schema.String, tone: Schema.Literals(['accent', 'success', 'warning', 'danger']), text: Schema.String, duration: Schema.optionalKey(Schema.Duration) })) {}

const Action = UiSchema.TaggedEnum({ Pushed: { toast: Toast }, Dismissed: { id: Schema.String } });

const Message = UiSchema.TaggedEnum({ Synced: { toasts: Schema.Array(Toast) }, Expired: { id: Schema.String } });

// --- [STATE] ---------------------------------------------------------------------------

const queue: Atom.Writable<readonly Toast[], (typeof Action)['Type']> = Atom.writable(
    (): readonly Toast[] => [],
    (context, action: (typeof Action)['Type']) =>
        context.setSelf(
            Action.match(action, {
                Pushed: ({ toast }) => [...context.get(queue), toast],
                Dismissed: ({ id }) => context.get(queue).filter((toast) => toast.id !== id),
            }),
        ),
).pipe(Atom.keepAlive);

const shared = UiAtom.share(queue, { name: 'Toasts', schema: Schema.Array(Toast) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const component = OpenTui.component({
    name: 'Toaster',
    model: Schema.Array(Toast),
    message: Message,
    reads: { theme: Theme.shared, toasts: { provider: shared, onChange: (toasts: readonly Toast[]) => Message.Synced({ toasts }) } },
}).make({
    init: () => [],
    update: ($, message) => Message.match(message, { Synced: ({ toasts }) => toasts, Expired: ({ id }) => $.run(shared.set(Action.Dismissed({ id }))) }),
    subscriptions: ({ model }) =>
        model.flatMap(({ id, duration }) =>
            Option.fromUndefinedOr(duration).pipe(
                Option.map((lifetime) => Subscription.make('@rasm/tui/Toaster', [id, Duration.toMillis(lifetime)], ([held, millis]) => Stream.fromEffect(Effect.sleep(millis)).pipe(Stream.as(Message.Expired({ id: held }))))),
                Option.toArray,
            ),
        ),
    view: (h) =>
        h.box.style({ position: 'absolute', right: 1, bottom: 1, zIndex: 1, flexDirection: 'column', gap: 1, alignItems: 'flex-end' }).children(
            h.reads.toasts.map(({ id, tone, text }) =>
                h.box
                    .key(id)
                    .style({ ...h.reads.theme.box({ surface: 'elevated', border: tone }), paddingX: 1 })
                    .children(h.text.style(h.reads.theme.text(tone, TextAttributes.BOLD)).children(text)),
            ),
        ),
});

const Toaster = Object.assign(component, { Toast, push: (toast: Toast) => shared.set(Action.Pushed({ toast })), dismiss: (id: string) => shared.set(Action.Dismissed({ id })) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Toaster };
