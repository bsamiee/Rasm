import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Duration, Effect, Layer, Option, pipe, Schema, Stream } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom, UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Toast = Schema.Struct({ id: Schema.String, tone: ColorScheme.Tone, text: Schema.String, duration: Schema.optional(Schema.Duration) });

const Change = UiSchema.TaggedEnum({ Pushed: { toast: Toast }, Dismissed: { id: Toast.fields.id } });

const queue: Atom.Writable<readonly (typeof Toast.Type)[], (typeof Change)['Type']> = Atom.writable(
    (): readonly (typeof Toast.Type)[] => [],
    (context, change: (typeof Change)['Type']) => {
        const held = context.get(queue);
        context.setSelf(
            Change.match(change, {
                Pushed: ({ toast }) =>
                    pipe(
                        Array.findFirstIndex(held, ({ id }) => id === toast.id),
                        Option.flatMap((index) => Array.replace(held, index, toast)),
                        Option.getOrElse(() => [...held, toast]),
                    ),
                Dismissed: ({ id }) => held.filter((toast) => toast.id !== id),
            }),
        );
    },
).pipe(Atom.keepAlive);

const shared = UiAtom.share(queue, { name: 'Toasts' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Notice = OpenTui.component({ name: 'Toast', props: Schema.Struct({ toast: Toast, newest: Schema.Boolean }), model: Schema.Null, message: Change.cases.Dismissed, reads: TuiTheme.reads }).make({
    init: () => null,
    update: ($, dismissal) => $.run(shared.set(dismissal)),
    subscriptions: ({ props: { newest, toast } }) => {
        const dismissal = Change.Dismissed({ id: toast.id });
        return [newest && TuiKeymap.subscribe([{ on: 'dismiss', message: dismissal }], 'fallback'), toast.duration !== undefined && Subscription.make('@rasm/tui/Toast/Expiry', [Duration.toMillis(toast.duration), toast.tone, toast.text], ([millis]) => Effect.sleep(millis).pipe(Effect.as(dismissal), Stream.fromEffect))];
    },
    view: (h) => {
        const theme = TuiTheme.from(h.reads);
        const { id, tone, text } = h.props.toast;
        return h.box
            .on('mousedown', Change.Dismissed({ id }))
            .style({ ...theme.box({ border: `${tone}-border` }), ...theme.inset('inset') })
            .children(h.text.style({ ...theme.text(), maxWidth: theme.measure }).children(text));
    },
});

const component = OpenTui.component({ name: 'Toaster', props: Schema.Struct({ limit: Schema.Int.check(Schema.isGreaterThan(0)) }), model: Schema.Null, message: Schema.Never, reads: { ...TuiTheme.reads, toasts: shared } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.box.style(TuiTheme.from(h.reads).stack('column', 'item')).children(Array.takeRight(h.reads.toasts, h.props.limit).map((toast, index, drawn) => Notice(h, { key: toast.id, props: { toast, newest: index === drawn.length - 1 } }))),
});

const change = (applied: (typeof Change)['Type']) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(queue, applied));

const Toaster = Object.assign(component, {
    Toast,
    Change,
    queue: shared,
    push: (toast: typeof Toast.Type) => change(Change.Pushed({ toast })),
    dismiss: (id: (typeof Toast.Type)['id']) => change(Change.Dismissed({ id })),
    layer: ({ limit, placement }: { readonly limit: number; readonly placement: (typeof TuiOverlay.Placement)['Type'] }) =>
        Layer.effectDiscard(TuiOverlay.use((overlay) => overlay.open({ kind: 'toast', placement, content: component, props: { limit }, resolve: Option.none })).pipe(Effect.forkScoped({ startImmediately: true }))),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Toaster };
