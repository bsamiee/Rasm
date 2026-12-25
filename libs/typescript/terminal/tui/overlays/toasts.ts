import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Cause, Context, Duration, Effect, Exit, Layer, Number, Option, pipe, Ref, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom, UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Toast = Schema.Struct({ id: Schema.String, title: Schema.String, description: Schema.optional(Schema.String), tone: Schema.optional(ColorScheme.Tone), duration: Schema.optional(Schema.Duration) });

const Change = UiSchema.TaggedEnum({ Added: { toast: Toast }, Closed: { id: Toast.fields.id } });

type Added = Omit<typeof Toast.Type, 'id' | 'duration'> & { readonly id?: string | undefined; readonly duration?: Duration.Input | undefined };

const queue: Atom.Writable<readonly (typeof Toast.Type)[], (typeof Change)['Type']> = Atom.writable(
    (): readonly (typeof Toast.Type)[] => [],
    (context, change: (typeof Change)['Type']) => {
        const held = context.get(queue);
        context.setSelf(
            Change.match(change, {
                Added: ({ toast }) =>
                    pipe(
                        Array.findFirstIndex(held, ({ id }) => id === toast.id),
                        Option.flatMap((index) => Array.replace(held, index, toast)),
                        Option.getOrElse(() => [...held, toast]),
                    ),
                Closed: ({ id }) => held.filter((toast) => toast.id !== id),
            }),
        );
    },
).pipe(Atom.keepAlive);

const shared = UiAtom.share(queue, { name: 'Toasts' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Notice = OpenTui.component({ name: 'Toast', props: Schema.Struct({ toast: Toast, newest: Schema.Boolean }), model: Schema.Null, message: Change.cases.Closed, reads: TuiTheme.reads }).make({
    init: () => null,
    update: ($, closed) => $.run(shared.set(closed)),
    subscriptions: ({ props: { newest, toast } }) => {
        const closed = Change.Closed({ id: toast.id });
        const { duration, ...shown } = toast;
        return [
            newest && TuiKeymap.subscribe([{ on: 'dismiss', message: closed }], 'fallback'),
            duration !== undefined && Subscription.make('@rasm/tui/Toast/Expiry', [Duration.toMillis(duration), ...Struct.keys(shown).map((name) => shown[name] ?? null)], ([millis]) => Effect.sleep(millis).pipe(Effect.as(closed), Stream.fromEffect)),
        ];
    },
    view: (h) => {
        const theme = TuiTheme.from(h.reads);
        const { id, title, description, tone } = h.props.toast;
        const line = { wrapMode: 'word', maxWidth: theme.measure } as const;
        return h.box
            .on('mousedown', Change.Closed({ id }))
            .style({ ...theme.box({ border: UndefinedOr.map(tone, (name) => `${name}-border` as const) }), ...theme.inset('inset'), flexDirection: 'column' })
            .children(h.text.style({ ...theme.text(), ...line }).children(title), description !== undefined && h.text.style({ ...theme.text('secondary'), ...line }).children(description));
    },
});

const Stack = OpenTui.component({ name: 'Toasts', props: Schema.Struct({ limit: Schema.Int }), model: Schema.Null, message: Schema.Never, reads: { ...TuiTheme.reads, toasts: shared } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.style(TuiTheme.from(h.reads).stack('column', 'item')).children(Array.takeRight(h.reads.toasts, h.props.limit).map((toast, index, drawn) => Notice(h, { key: toast.id, props: { toast, newest: index === drawn.length - 1 } }))),
});

const make = Effect.fnUntraced(function* ({ limit = 3, placement = TuiOverlay.Placement.cases.Aligned.make({ horizontal: 'end', vertical: 'end' }) }: { readonly limit?: number | undefined; readonly placement?: (typeof TuiOverlay.Placement)['Type'] | undefined } = {}) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const overlay = yield* TuiOverlay;
    const counter = yield* Ref.make(0);
    yield* overlay.open({ kind: 'toast', placement, content: Stack, props: { limit }, resolve: Option.none }).pipe(Effect.forkScoped({ startImmediately: true }));
    return {
        add: Effect.fnUntraced(function* ({ id: given, duration, ...toast }: Added) {
            const id = given ?? `toast-${yield* Ref.updateAndGet(counter, Number.increment)}`;
            registry.set(queue, Change.Added({ toast: { ...toast, id, duration: UndefinedOr.map(duration, Duration.fromInputUnsafe) } }));
            return id;
        }),
        close: (id: (typeof Toast.Type)['id']) => Effect.sync(() => registry.set(queue, Change.Closed({ id }))),
    };
});

class TuiToasts extends Context.Service<TuiToasts>()('@rasm/tui/overlays/toasts/TuiToasts', { make }) {
    static readonly layer = (options?: Parameters<typeof make>[0]) => Layer.effect(TuiToasts, make(options));

    static readonly track =
        <A, E>({ id: given, loading, success, failure }: { readonly id?: string | undefined; readonly loading: Omit<Added, 'id'>; readonly success: (value: A) => Omit<Added, 'id'>; readonly failure: (error: E) => Omit<Added, 'id'> }) =>
        <R>(self: Effect.Effect<A, E, R>): Effect.Effect<A, E, R | TuiToasts> =>
            TuiToasts.use((toasts) =>
                Effect.flatMap(toasts.add({ ...loading, id: given }), (id) =>
                    Effect.onExit(self, Exit.match({ onSuccess: (value) => toasts.add({ ...success(value), id }), onFailure: (cause) => Option.match(Cause.findErrorOption(cause), { onNone: () => toasts.close(id), onSome: (error) => toasts.add({ ...failure(error), id }) }) })),
                ),
            );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiToasts };
