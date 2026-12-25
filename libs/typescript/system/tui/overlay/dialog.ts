import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Effect, flow, Function, Layer, Option, Predicate, Schema, Struct, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, UiSchema, type Validation } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';
import { ActionRow } from '#/widgets/action-row';
import { Form } from '#/widgets/form';
import { List } from '#/widgets/list';

// --- [VALUES] --------------------------------------------------------------------------

const ANSWERS = [false, true] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Frame = { title: Schema.optionalKey(Schema.String), placement: Schema.optionalKey(Overlay.Placement) };

const Alert = { body: Schema.String, accept: Schema.String, reject: Schema.String, destructive: Schema.optionalKey(Schema.Boolean) };

const Listing = { items: Schema.NonEmptyArray(List.Item), filter: Schema.optionalKey(Schema.Struct({ placeholder: Schema.optionalKey(Schema.String) })), empty: Schema.optionalKey(Schema.String) };

class DialogConfirm extends Command.Service<DialogConfirm>()('@rasm/tui/Dialog/Confirm', { args: { ...Frame, ...Alert }, success: Schema.Boolean }) {
    static readonly #Message = UiSchema.TaggedEnum({ Focused: { value: DialogConfirm.success }, Answered: { value: DialogConfirm.success } });

    static readonly #content = OpenTui.component({ name: 'Confirm', props: Schema.Struct({ ...Alert, ground: ColorScheme.Ground }), model: DialogConfirm.success, message: DialogConfirm.#Message, events: DialogConfirm.#Message.cases.Answered, reads: { theme: Theme.shared } }).make({
        init: ($) => $.props.destructive !== true,
        update: ($, message) => DialogConfirm.#Message.match(message, { Focused: ({ value }) => value, Answered: (answer) => $.emit(answer) }),
        subscriptions: ({ model, props }) => [
            KeyMap.subscribe([
                ...KeyMap.traverse(ANSWERS, model, { to: (value) => DialogConfirm.#Message.Focused({ value }), along: ['next', 'previous', 'right', 'left'] }),
                { on: 'accept', message: DialogConfirm.#Message.Answered({ value: model }), desc: named(props)(model) },
                { on: 'dismiss', message: DialogConfirm.#Message.Answered({ value: false }), desc: props.reject },
            ]),
        ],
        view: (h, focused) => {
            const { theme } = h.reads;
            const { ground, body } = h.props;
            return h.box
                .style(theme.stack('column', 'item'))
                .children(
                    h.text.style({ ...theme.text('neutral-text', { ground }), wrapMode: 'word', maxWidth: Theme.measure }).children(body),
                    ActionRow(h, { props: { labels: Array.map(ANSWERS, named(h.props)), selected: ANSWERS.indexOf(focused), focused: true, ground }, onEmit: ({ index }) => DialogConfirm.#Message.Answered({ value: Array.getUnsafe(ANSWERS, index) }) }),
                );
        },
    });

    static readonly open = ({ title, placement, ...alert }: Parameters<typeof DialogConfirm.make>[0]) =>
        Overlay.use((overlay) => overlay.open({ frame: { title }, placement, result: DialogConfirm.success, content: DialogConfirm.#content, props: ({ ground }) => ({ ...alert, ground }), settle: answered, close: () => Effect.succeedSome(false) }));
}

class DialogPrompt extends Command.Service<DialogPrompt>()('@rasm/tui/Dialog/Prompt', {
    args: {
        ...Frame,
        ...Struct.Record(['label', 'submit'], Schema.String),
        ...Struct.Record(['placeholder', 'initial', 'required'], Schema.optionalKey(Schema.String)),
        rules: Schema.declare((rule): rule is Validation.Rule<string> => Array.isArray(rule) && Predicate.isTupleOf(rule, 2) && Predicate.isFunction(rule[0])).pipe(Schema.Array, Schema.optionalKey),
    },
    success: Schema.Option(Schema.String),
}) {
    static readonly open = ({ label, placeholder, initial, required, rules, ...form }: Parameters<typeof DialogPrompt.make>[0]) =>
        Form.run({ ...form, initial: UndefinedOr.map(initial, (value) => ({ value })), fields: { value: { label, placeholder, rules, required: UndefinedOr.map(required, Function.constant) } } }).pipe(Effect.map(Option.flatMap(Struct.get('value'))));
}

class DialogChoose extends Command.Service<DialogChoose>()('@rasm/tui/Dialog/Choose', { args: { ...Frame, ...Listing }, success: Schema.Option(List.Item) }) {
    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: DialogChoose.success } });

    static readonly #content = OpenTui.component({ name: 'Choose', props: Schema.Struct({ ...Listing, ground: ColorScheme.Ground }), model: Schema.Null, message: DialogChoose.#Message, events: DialogChoose.#Message }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        subscriptions: () => [KeyMap.subscribe([{ on: 'dismiss', message: DialogChoose.#Message.Answered({ value: Option.none() }) }])],
        view: (h) =>
            h.box
                .style({ flexDirection: 'row' })
                .children(
                    h.box
                        .style({ flexShrink: 1, flexBasis: Theme.measure })
                        .children(List(h, { props: { ...h.props, items: AsyncResult.success(h.props.items), focused: true }, onEmit: List.Event.match({ Activated: ({ item }) => DialogChoose.#Message.Answered({ value: Option.some(item) }), Highlighted: () => undefined, Marked: () => undefined }) })),
                ),
    });

    static readonly open = ({ title, placement, ...listing }: Parameters<typeof DialogChoose.make>[0]) =>
        Overlay.use((overlay) => overlay.open({ frame: { title }, placement, result: DialogChoose.success, content: DialogChoose.#content, props: ({ ground }) => ({ ...listing, ground }), settle: answered, close: () => Effect.succeedSome(Option.none()) }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = <A>({ value }: { readonly value: A }) => Option.some(value);

const named =
    ({ accept, reject }: { readonly accept: string; readonly reject: string }) =>
    (answer: boolean) =>
        answer ? accept : reject;

const implement = <A, B>(open: (args: A) => Effect.Effect<B, never, Overlay>) => Effect.map(Effect.context<Overlay>(), (context) => flow(open, Effect.provideContext(context)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Dialog = { layer: Layer.mergeAll(DialogConfirm.toLayer(implement(DialogConfirm.open)), DialogPrompt.toLayer(implement(DialogPrompt.open)), DialogChoose.toLayer(implement(DialogChoose.open))) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialog, DialogChoose, DialogConfirm, DialogPrompt };
