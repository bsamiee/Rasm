import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Effect, flow, Layer, Option, Predicate, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, UiSchema, type Validation } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';
import { ActionRow } from '#/widgets/action-row';
import { Form } from '#/widgets/form';
import { List } from '#/widgets/list';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ANSWERS = [false, true] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Frame = { title: Schema.optionalKey(Schema.String), placement: Schema.optionalKey(Overlay.Placement) };

const Alert = { body: Schema.String, accept: Schema.String, reject: Schema.String, destructive: Schema.optionalKey(Schema.Boolean) };

const Field = { label: Schema.String, submit: Schema.String, placeholder: Schema.optionalKey(Schema.String), initial: Schema.optionalKey(Schema.String) };

const Check = {
    required: Schema.optionalKey(Schema.String),
    rules: Schema.declare((rule): rule is Validation.Rule<string> => Array.isArray(rule) && Predicate.isTupleOf(rule, 2) && Predicate.isFunction(rule[0])).pipe(Schema.Array, Schema.optionalKey),
};

const Listing = { items: Schema.NonEmptyArray(List.Item), filter: Schema.optionalKey(Schema.Struct({ placeholder: Schema.optionalKey(Schema.String) })), empty: Schema.optionalKey(Schema.String) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = <A>({ value }: { readonly value: A }) => Option.some(value);

const named =
    ({ accept, reject }: { readonly accept: string; readonly reject: string }) =>
    (answer: boolean) =>
        answer ? accept : reject;

const implement = <A, B>(open: (args: A) => Effect.Effect<B, never, Overlay>) => Effect.map(Effect.context<Overlay>(), (context) => flow(open, Effect.provideContext(context)));

// --- [COMPOSITION] ---------------------------------------------------------------------

class Confirm extends Command.Service<Confirm>()('@rasm/tui/Dialog/Confirm', { args: { ...Frame, ...Alert }, success: Schema.Boolean }) {
    static readonly #Message = UiSchema.TaggedEnum({ Focused: { value: Confirm.success }, Answered: { value: Confirm.success } });

    static readonly #content = OpenTui.component({
        name: 'Confirm',
        props: Schema.Struct({ ...Alert, ground: ColorScheme.Ground }),
        model: Confirm.success,
        message: Confirm.#Message,
        events: Confirm.#Message.cases.Answered,
        reads: { theme: Theme.shared },
    }).make({
        init: ($) => $.props.destructive !== true,
        update: ($, message) => Confirm.#Message.match(message, { Focused: ({ value }) => value, Answered: (answer) => $.emit(answer) }),
        subscriptions: ({ model, props }) => [
            KeyMap.subscribe([
                ...KeyMap.traverse(ANSWERS, model, { to: (value) => Confirm.#Message.Focused({ value }), along: ['next', 'previous', 'right', 'left'] }),
                { on: 'accept', message: Confirm.#Message.Answered({ value: model }), desc: named(props)(model) },
                { on: 'dismiss', message: Confirm.#Message.Answered({ value: false }), desc: props.reject },
            ]),
        ],
        view: (h, focused) => {
            const { theme } = h.reads;
            const { ground, body } = h.props;
            return h.box
                .style(theme.stack('column', 'item'))
                .children(
                    h.text.style({ ...theme.text('foreground', { ground }), wrapMode: 'word', maxWidth: Theme.measure }).children(body),
                    ActionRow(h, { props: { labels: Array.map(ANSWERS, named(h.props)), selected: ANSWERS.indexOf(focused), focused: true, ground }, onEmit: ({ index }) => Confirm.#Message.Answered({ value: Array.getUnsafe(ANSWERS, index) }) }),
                );
        },
    });

    static readonly open = ({ title, placement, ...alert }: Command.ArgsOf<typeof Frame & typeof Alert>) =>
        Overlay.use((overlay) => overlay.open({ frame: { title }, placement, result: Confirm.success, content: Confirm.#content, props: ({ ground }) => ({ ...alert, ground }), settle: answered, close: () => Effect.succeedSome(false) }));
}

class Prompt extends Command.Service<Prompt>()('@rasm/tui/Dialog/Prompt', { args: { ...Frame, ...Field, ...Check }, success: Schema.Option(Schema.String) }) {
    static readonly open = ({ label, placeholder, initial, required, rules, ...form }: Command.ArgsOf<typeof Frame & typeof Field & typeof Check>) => {
        const shown = { ...form, ...Option.match(Option.fromUndefinedOr(initial), { onNone: () => ({}), onSome: (value) => ({ initial: { value } }) }) };
        return Option.match(Option.fromUndefinedOr(required), {
            onNone: () => Form.run({ ...shown, fields: { value: { label, placeholder, rules } } }).pipe(Effect.map(Option.flatMap(({ value }) => value))),
            onSome: (message) => Form.run({ ...shown, fields: { value: { label, placeholder, rules, required: message } } }).pipe(Effect.map(Option.map(({ value }) => value))),
        });
    };
}

class Choose extends Command.Service<Choose>()('@rasm/tui/Dialog/Choose', { args: { ...Frame, ...Listing }, success: Schema.Option(List.Item) }) {
    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: Choose.success } });

    static readonly #content = OpenTui.component({
        name: 'Choose',
        props: Schema.Struct({ ...Listing, ground: ColorScheme.Ground }),
        model: Schema.Null,
        message: Choose.#Message,
        events: Choose.#Message,
    }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        subscriptions: () => [KeyMap.subscribe([{ on: 'dismiss', message: Choose.#Message.Answered({ value: Option.none() }) }])],
        view: (h) =>
            h.box.style({ flexDirection: 'row' }).children(
                h.box.style({ flexShrink: 1, flexBasis: Theme.measure }).children(
                    List(h, {
                        props: { ...h.props, items: AsyncResult.success(h.props.items), focused: true },
                        onEmit: List.Event.match({ Activated: ({ item }) => Choose.#Message.Answered({ value: Option.some(item) }), Highlighted: () => undefined, Marked: () => undefined }),
                    }),
                ),
            ),
    });

    static readonly open = ({ title, placement, ...listing }: Command.ArgsOf<typeof Frame & typeof Listing>) =>
        Overlay.use((overlay) => overlay.open({ frame: { title }, placement, result: Choose.success, content: Choose.#content, props: ({ ground }) => ({ ...listing, ground }), settle: answered, close: () => Effect.succeedSome(Option.none()) }));
}

const Dialog = {
    Confirm,
    Prompt,
    Choose,
    layer: Layer.mergeAll(Confirm.toLayer(implement(Confirm.open)), Prompt.toLayer(implement(Prompt.open)), Choose.toLayer(implement(Choose.open))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialog };
