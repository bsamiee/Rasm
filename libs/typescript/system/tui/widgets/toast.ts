import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/scheme';
import { Array, Duration, Effect, Layer, Option, pipe, Schema, Stream, Struct } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Component, Subscription, UiAtom, UiSchema } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';

// --- [MODELS] --------------------------------------------------------------------------

class Toast extends Schema.Opaque<Toast>()(
    Schema.Struct({
        id: Schema.String,
        tone: pipe(ColorScheme.fields.seeds.fields, Struct.omit(['light', 'dark']), Struct.keys, Schema.Literals),
        text: Schema.String,
        duration: Schema.optionalKey(Schema.Duration),
    }),
) {}

class Props extends Schema.Opaque<Props>()(Schema.Struct({ ground: ColorScheme.Ground, limit: Schema.Int.check(Schema.isGreaterThan(0)) })) {}

const Action = UiSchema.TaggedEnum({ Pushed: { toast: Toast }, Dismissed: { id: Toast.fields.id } });

const Message = UiSchema.TaggedEnum({ Synced: { toasts: Schema.Array(Toast) }, Dismissed: { id: Toast.fields.id } });

// --- [STATE] ---------------------------------------------------------------------------

const queue: Atom.Writable<readonly Toast[], (typeof Action)['Type']> = Atom.writable(
    (): readonly Toast[] => [],
    (context, action: (typeof Action)['Type']) => {
        const held = context.get(queue);
        context.setSelf(
            Action.match(action, {
                Pushed: ({ toast }) =>
                    pipe(
                        Array.findFirstIndex(held, ({ id }) => id === toast.id),
                        Option.flatMap((index) => Array.replace(held, index, toast)),
                        Option.getOrElse(() => Array.append(held, toast)),
                    ),
                Dismissed: ({ id }) => Array.filter(held, (toast) => toast.id !== id),
            }),
        );
    },
).pipe(Atom.keepAlive);

const shared = UiAtom.share(queue, { name: 'Toasts' });

// --- [COMPOSITION] ---------------------------------------------------------------------

const scoped = Component.provide(
    OpenTui.component({ name: 'Toaster', props: Props, model: Schema.Array(Toast), message: Message, reads: { theme: Theme.shared } }).make({
        init: () => [],
        update: ($, message) => Message.match(message, { Synced: ({ toasts }) => toasts, Dismissed: ({ id }) => $.run(shared.set(Action.Dismissed({ id }))) }),
        subscriptions: ({ model, props }) => {
            const drawn = Array.takeRight(model, props.limit);
            return [
                Subscription.make(
                    '@rasm/tui/Toaster',
                    AtomRegistry.AtomRegistry.useSync(AtomRegistry.toStream(queue)).pipe(
                        Stream.unwrap,
                        Stream.map((toasts) => Message.Synced({ toasts })),
                    ),
                ),
                ...Array.last(drawn).pipe(
                    Option.map(({ id }) => KeyMap.subscribe([{ on: 'dismiss', message: Message.Dismissed({ id }) }], 'fallback')),
                    Option.toArray,
                ),
                ...drawn.map(({ id, tone, text, duration }) => duration !== undefined && Subscription.make('@rasm/tui/Toaster/Expiry', [id, Duration.toMillis(duration), tone, text], ([held, millis]) => Effect.sleep(millis).pipe(Effect.as(Message.Dismissed({ id: held })), Stream.fromEffect))),
            ];
        },
        view: (h, toasts) => {
            const { theme } = h.reads;
            const { ground, limit } = h.props;
            return h.box.style(theme.stack('column', 'item')).children(
                Array.takeRight(toasts, limit).map(({ id, tone, text }) =>
                    h.box
                        .key(id)
                        .on('mousedown', Message.Dismissed({ id }))
                        .style({ ...theme.frame({ ground, border: tone }), ...theme.inset('inset') })
                        .children(h.text.style({ ...theme.text('foreground', { ground }), maxWidth: Theme.measure }).children(text)),
                ),
            );
        },
    }),
    Layer.succeed(KeyMap.Scope, Option.none()),
);

const Toaster = Object.assign(scoped, {
    Toast,
    push: (toast: Toast) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(queue, Action.Pushed({ toast }))),
    dismiss: (id: Toast['id']) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(queue, Action.Dismissed({ id }))),
    layer: ({ limit, placement }: Pick<Props, 'limit'> & { readonly placement: (typeof Overlay.Placement.cases.Edge)['Type'] }) =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const overlay = yield* Overlay;
                const registry = yield* AtomRegistry.AtomRegistry;
                yield* AtomRegistry.toStream(registry, queue).pipe(
                    Stream.map(Array.isReadonlyArrayNonEmpty),
                    Stream.changes,
                    Stream.switchMap((shown) => (shown ? overlay.open({ kind: Overlay.Kind.cases.Notification.make({}), placement, result: Schema.Never, content: scoped, props: ({ ground }) => ({ ground, limit }), settle: Option.none }).pipe(Stream.fromEffect) : Stream.empty)),
                    Stream.runDrain,
                    Effect.forkScoped,
                );
            }),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Toaster };
