import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Cause, Context, type Duration, Effect, Exit, FiberMap, Layer, Number, Option, pipe, Ref, Schema, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { UiAtom, UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Toast = Schema.Struct({ id: Schema.String, title: Schema.String, description: Schema.optional(Schema.String), tone: Schema.optional(ColorScheme.Tone) });

const Change = UiSchema.TaggedEnum({ Added: { toast: Toast }, Closed: { id: Toast.fields.id } });

type Added = Omit<typeof Toast.Type, 'id'> & { readonly id?: string | undefined; readonly duration?: Duration.Input | undefined };

const queue: Atom.Writable<readonly (typeof Toast.Type)[], (typeof Change)['Type']> = Atom.writable(
    (): readonly (typeof Toast.Type)[] => [],
    (context, change: (typeof Change)['Type']) => {
        const toasts = context.get(queue);
        context.setSelf(
            Change.match(change, {
                Added: ({ toast }) =>
                    pipe(
                        Array.findFirstIndex(toasts, ({ id }) => id === toast.id),
                        Option.flatMap((index) => Array.replace(toasts, index, toast)),
                        Option.getOrElse(() => [...toasts, toast]),
                    ),
                Closed: ({ id }) => toasts.filter((toast) => toast.id !== id),
            }),
        );
    },
).pipe(Atom.keepAlive);

const shared = UiAtom.share(queue, { name: 'Toasts' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ToastView = OpenTui.component({ name: 'Toast', props: Schema.Struct({ toast: Toast, newest: Schema.Boolean }), model: Schema.Null, message: Change.cases.Closed, reads: TuiTheme.reads }).make({
    init: () => null,
    update: ($, closed) => $.run(shared.set(closed)),
    subscriptions: ({ props: { newest, toast } }) => [newest && TuiKeymap.subscribe([{ on: 'dismiss', message: Change.Closed({ id: toast.id }) }], 'fallback')],
    view: (h) => {
        const theme = TuiTheme.from(h.reads);
        const { id, title, description, tone } = h.props.toast;
        return h.box
            .style({ ...theme.box({ border: UndefinedOr.map(tone, (name) => `${name}-border` as const), maxWidth: theme.measure }), ...theme.inset('inset'), flexDirection: 'column' })
            .prop('clicks', true)
            .on('mouseup', Change.Closed({ id }))
            .children(h.text.style({ ...theme.text(), wrapMode: 'word' }).children(title), description !== undefined && h.text.style({ ...theme.text('secondary'), wrapMode: 'word' }).children(description));
    },
});

const Stack = OpenTui.component({ name: 'Toasts', props: Schema.Struct({ limit: Schema.Int }), model: Schema.Null, message: Schema.Never, reads: { ...TuiTheme.reads, toasts: shared } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.style(TuiTheme.from(h.reads).stack('column', 'item')).children(Array.takeRight(h.reads.toasts, h.props.limit).map((toast, index, visibleToasts) => ToastView(h, { key: toast.id, props: { toast, newest: index === visibleToasts.length - 1 } }))),
});

const make = Effect.fnUntraced(function* ({ limit = 3, placement = TuiOverlay.Placement.cases.Aligned.make({ horizontal: 'end', vertical: 'end' }) }: { readonly limit?: number | undefined; readonly placement?: (typeof TuiOverlay.Placement)['Type'] | undefined } = {}) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const overlay = yield* TuiOverlay;
    const counter = yield* Ref.make(0);
    const expiries = yield* FiberMap.make<string>();
    const close = (id: (typeof Toast.Type)['id']) => Effect.sync(() => registry.set(queue, Change.Closed({ id })));
    yield* overlay.open({ kind: 'toast', placement, content: Stack, props: { limit }, resolve: Option.none }).pipe(Effect.forkScoped({ startImmediately: true }));
    return {
        add: Effect.fn('TuiToasts.add')(function* ({ id: givenId, duration, ...toast }: Added) {
            const id = givenId ?? `toast-${yield* Ref.updateAndGet(counter, Number.increment)}`;
            registry.set(queue, Change.Added({ toast: { ...toast, id } }));
            yield* UndefinedOr.match(duration, { onUndefined: () => FiberMap.remove(expiries, id), onDefined: (span) => close(id).pipe(Effect.delay(span), FiberMap.run(expiries, id)) });
            return id;
        }),
        close: (id: (typeof Toast.Type)['id']) => FiberMap.remove(expiries, id).pipe(Effect.andThen(close(id))),
    };
});

class TuiToasts extends Context.Service<TuiToasts>()('@rasm/tui/overlays/toasts/TuiToasts', { make }) {
    static readonly layer = (options?: Parameters<typeof make>[0]) => Layer.effect(TuiToasts, make(options));

    static readonly track =
        <A, E>({ id: givenId, loading, success, failure }: { readonly id?: string | undefined; readonly loading: Omit<Added, 'id'>; readonly success: (value: A) => Omit<Added, 'id'>; readonly failure: (cause: Cause.Cause<E>) => Omit<Added, 'id'> }) =>
        <R>(self: Effect.Effect<A, E, R>): Effect.Effect<A, E, R | TuiToasts> =>
            TuiToasts.use((toasts) => Effect.flatMap(toasts.add({ ...loading, id: givenId }), (id) => Effect.onExit(self, Exit.match({ onSuccess: (value) => toasts.add({ ...success(value), id }), onFailure: (cause) => (Cause.hasInterruptsOnly(cause) ? toasts.close(id) : toasts.add({ ...failure(cause), id })) }))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiToasts };
