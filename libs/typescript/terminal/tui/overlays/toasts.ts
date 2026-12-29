import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Cause, Context, type Duration, Effect, Exit, FiberMap, Layer, Number, Option, Ref, Schema, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, UiAtom } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Dismissal = Schema.declare((value): value is Effect.Effect<void> => Effect.isEffect(value));

const Toast = Schema.Struct({ dismissal: Dismissal, id: Schema.String, title: Schema.String, description: Schema.optional(Schema.String), tone: Schema.optional(ColorScheme.Tone) });

type Added = Omit<typeof Toast.Type, 'id' | 'dismissal'> & { readonly id?: string | undefined; readonly duration?: Duration.Input | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const queues = Atom.family((_: symbol) => Atom.make<readonly (typeof Toast.Type)[]>([]));

const dismiss = Command.make('@rasm/tui/Toasts/Close', { args: { dismissal: Dismissal } }, ({ dismissal }) => dismissal);

const ToastView = OpenTui.component({ name: 'Toast', props: Schema.Struct({ toast: Toast, newest: Schema.Boolean }), model: Schema.Null, message: Toast.fields.id, reads: TuiTheme.reads }).make({
    init: () => null,
    update: ($) => $.run(dismiss.make({ dismissal: $.props.toast.dismissal }).pipe(Command.asNoop)),
    subscriptions: ({ props: { newest, toast } }) => [newest && TuiKeymap.subscribe([{ on: 'dismiss', message: toast.id }], 'fallback')],
    view: (h) => {
        const theme = TuiTheme.from(h.reads);
        const { id, title, description, tone } = h.props.toast;
        return h.box
            .style({ ...theme.box({ border: UndefinedOr.map(tone, (name) => `${name}-border` as const), maxWidth: theme.measure }), ...theme.inset('inset'), flexDirection: 'column' })
            .prop('clicks', true)
            .on('mouseup', () => id)
            .children(h.text.style({ ...theme.text(), wrapMode: 'word' }).children(title), description !== undefined && h.text.style({ ...theme.text('secondary'), wrapMode: 'word' }).children(description));
    },
});

const Stack = OpenTui.component({ name: 'Toasts', props: Schema.Struct({ limit: Schema.Int, owner: Schema.Symbol }), model: Schema.Null, message: Schema.Never, reads: { ...TuiTheme.reads, toasts: { provider: UiAtom.family(queues, { name: 'Toasts' }), select: (_, props) => props.owner } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.style(TuiTheme.from(h.reads).stack('column', 'item')).children(Array.takeRight(h.reads.toasts, h.props.limit).map((toast, index, visible) => ToastView(h, { key: toast.id, props: { toast, newest: index === visible.length - 1 } }))),
});

const make = Effect.fnUntraced(function* ({ limit = 3, placement = TuiOverlay.Placement.cases.Aligned.make({ horizontal: 'end', vertical: 'end' }) }: { readonly limit?: number | undefined; readonly placement?: (typeof TuiOverlay.Placement)['Type'] | undefined } = {}) {
    const registry = yield* AtomRegistry.AtomRegistry;
    const overlay = yield* TuiOverlay;
    const counter = yield* Ref.make(0);
    const expiries = yield* FiberMap.make<string>();
    const owner = Symbol(Stack.definition.name);
    const queue = queues(owner);
    yield* AtomRegistry.mount(registry, queue);
    const remove = (id: string) => Effect.sync(() => registry.update(queue, (toasts) => toasts.filter((toast) => toast.id !== id)));
    const close = (id: string) => remove(id).pipe(Effect.andThen(FiberMap.remove(expiries, id)));
    yield* overlay.open({ kind: 'toast', placement, content: Stack, props: { owner, limit }, resolve: Option.none }).pipe(Effect.forkScoped({ startImmediately: true }));
    return {
        add: Effect.fn('TuiToasts.add')(function* ({ id: givenId, duration, ...toast }: Added) {
            const id = givenId ?? `toast-${yield* Ref.updateAndGet(counter, Number.increment)}`;
            registry.update(queue, (toasts) => {
                const index = toasts.findIndex((item) => item.id === id);
                const entry = { ...toast, id, dismissal: close(id) };
                return index === -1 ? [...toasts, entry] : toasts.with(index, entry);
            });
            yield* UndefinedOr.match(duration, { onUndefined: () => FiberMap.remove(expiries, id), onDefined: (span) => remove(id).pipe(Effect.delay(span), FiberMap.run(expiries, id)) });
            return id;
        }),
        close,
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
