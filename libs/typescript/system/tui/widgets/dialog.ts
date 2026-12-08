import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/scheme';
import { Array, Context, Effect, flow, Layer, Option, Predicate, Record, Schema, Scope } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Component, UiSchema, Validation } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';
import { List } from '#/widgets/list';

// --- [TYPES] ---------------------------------------------------------------------------

type Hosted = Component.Requirements<Parameters<Overlay['Service']['open']>[0]['content']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ANSWERS = [false, true] as const;

const STEPS = { next: 1, right: 1, previous: -1, left: -1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Frame = { title: Schema.optionalKey(Schema.String), placement: Schema.optionalKey(Overlay.Placement) };

const Alert = { body: Schema.String, accept: Schema.String, reject: Schema.String, destructive: Schema.optionalKey(Schema.Boolean) };

const Field = { label: Schema.String, submit: Schema.String, placeholder: Schema.optionalKey(Schema.String), initial: Schema.optionalKey(Schema.String) };

const Check = {
    required: Schema.optionalKey(Schema.String),
    rules: Schema.optionalKey(Schema.Array(Schema.declare((rule): rule is Validation.Rule<string> => Array.isArray(rule) && Predicate.isTupleOf(rule, 2) && Predicate.isFunction(rule[0])))),
};

const Listing = { items: Schema.NonEmptyArray(List.Item), filter: Schema.optionalKey(Schema.Struct({ placeholder: Schema.optionalKey(Schema.String) })), empty: Schema.optionalKey(Schema.String) };

const Entry = Validation.make({ value: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const modal = ({ title, placement = Overlay.Placement.cases.Center.make({}) }: { readonly title?: string | undefined; readonly placement?: (typeof Overlay.Placement)['Type'] | undefined }) => ({
    kind: Overlay.Kind.cases.Modal.make({}),
    placement,
    frame: { title },
});

const answered = <A>({ value }: { readonly value: A }) => Option.some(value);

const actions = <Msg>(h: OpenTui.H<Msg>, theme: Theme, ground: (typeof ColorScheme.Ground)['Type'], rows: ReadonlyArray<Omit<Parameters<Theme['row']>[0], 'ground'> & { readonly label: string; readonly message: Msg }>) =>
    h.box.style({ ...theme.stack('row', 'item'), justifyContent: 'flex-end' }).children(
        rows.map(({ label, message, ...state }) => {
            const { box, text } = theme.row({ ...state, ground });
            return h.box
                .key(label)
                .style({ ...box, ...theme.inset('inset') })
                .on('mousedown', message)
                .children(h.text.style(text).children(label));
        }),
    );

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
        subscriptions: ({ model }) => [
            KeyMap.subscribe([...Record.collect(STEPS, (on, step) => ({ on, message: Confirm.#Message.Focused({ value: KeyMap.cycle(ANSWERS, model, step) }) })), { on: 'accept', message: Confirm.#Message.Answered({ value: model }) }, { on: 'dismiss', message: Confirm.#Message.Answered({ value: false }) }]),
        ],
        view: (h, focused) => {
            const { theme } = h.reads;
            const { ground, body, accept, reject } = h.props;
            return h.box.style(theme.stack('column', 'item')).children(
                h.text.style({ ...theme.text('foreground', { ground }), wrapMode: 'word', maxWidth: Theme.measure }).children(body),
                actions(
                    h,
                    theme,
                    ground,
                    ANSWERS.map((value) => ({ label: value ? accept : reject, message: Confirm.#Message.Answered({ value }), selected: value === focused, focused: true })),
                ),
            );
        },
    });

    static readonly open = ({ title, placement, ...alert }: Command.ArgsOf<typeof Frame & typeof Alert>) => Overlay.use((overlay) => overlay.open({ ...modal({ title, placement }), result: Confirm.success, content: Confirm.#content, props: ({ ground }) => ({ ...alert, ground }), settle: answered }));
}

class Prompt extends Command.Service<Prompt>()('@rasm/tui/Dialog/Prompt', { args: { ...Frame, ...Field, ...Check }, success: Schema.Option(Schema.String) }) {
    static readonly #Message = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Submitted: {}, Answered: { value: Prompt.success } });

    static readonly #content = OpenTui.component({
        name: 'Prompt',
        props: Schema.Struct({ ...Field, validation: Schema.declare((held): held is typeof Entry => Predicate.hasProperty(held, 'validate')), ground: ColorScheme.Ground }),
        model: Entry.State,
        message: Prompt.#Message,
        events: Prompt.#Message.cases.Answered,
        reads: { theme: Theme.shared },
    }).make({
        init: ($) => $.props.validation.init({ value: $.props.initial ?? '' }),
        update: ($, message) => {
            const { validation } = $.props;
            return Prompt.#Message.match(message, {
                Edited: ({ value }) => validation.change($.model, 'value', value),
                Submitted: () => {
                    const tried = validation.submit($.model);
                    return Option.match(validation.validate(tried).value, { onNone: () => tried, onSome: ({ value }) => $.emit(Prompt.#Message.Answered({ value: Option.some(value) })) });
                },
                Answered: (answer) => $.emit(answer),
            });
        },
        subscriptions: () => [
            KeyMap.subscribe([
                { on: 'accept', message: Prompt.#Message.Submitted() },
                { on: 'dismiss', message: Prompt.#Message.Answered({ value: Option.none() }) },
            ]),
        ],
        view: (h, form) => {
            const { theme } = h.reads;
            const { ground, label, submit, placeholder, validation } = h.props;
            const field = validation.validate(form).fields.value;
            return h.box.style(theme.stack('column', 'item')).children(
                h.box.style({ flexDirection: 'column' }).children(
                    h.text.style(theme.text('secondary', { ground })).children(label),
                    h.box.style({ flexDirection: 'row' }).children(
                        h.input
                            .style({ ...theme.field(ground), flexGrow: 1, flexShrink: 1, flexBasis: Theme.measure })
                            .value(field.value)
                            .placeholder(placeholder ?? null)
                            .focused(true)
                            .on('input', ({ value }) => Prompt.#Message.Edited({ value })),
                    ),
                    Predicate.isTagged(field, 'Invalid') && field.errors.map((error) => h.text.key(error).style(theme.text('danger', { ground })).children(error)),
                ),
                actions(h, theme, ground, [{ label: submit, message: Prompt.#Message.Submitted(), selected: true, focused: false }]),
            );
        },
    });

    static readonly open = ({ title, placement, required, rules, ...field }: Command.ArgsOf<typeof Frame & typeof Field & typeof Check>) => {
        const validation = Validation.make({ value: { required, rules } });
        return Overlay.use((overlay) => overlay.open({ ...modal({ title, placement }), result: Prompt.success, content: Prompt.#content, props: ({ ground }) => ({ ...field, validation, ground }), settle: answered }));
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
                h.box.style({ flexGrow: 1, flexShrink: 1, flexBasis: Theme.measure }).children(
                    List(h, {
                        props: { ...h.props, items: AsyncResult.success(h.props.items), focused: true },
                        onEmit: List.Event.match({ Activated: ({ item }) => Choose.#Message.Answered({ value: Option.some(item) }), Highlighted: () => undefined, Marked: () => undefined }),
                    }),
                ),
            ),
    });

    static readonly open = ({ title, placement, ...listing }: Command.ArgsOf<typeof Frame & typeof Listing>) => Overlay.use((overlay) => overlay.open({ ...modal({ title, placement }), result: Choose.success, content: Choose.#content, props: ({ ground }) => ({ ...listing, ground }), settle: answered }));
}

const Dialog = {
    Confirm,
    Prompt,
    Choose,
    custom: <C extends Component.Any, A>({
        content,
        result,
        props,
        settle,
        ...frame
    }: Command.ArgsOf<typeof Frame> & {
        readonly content: C;
        readonly props: (layer: { readonly ground: (typeof ColorScheme.Ground)['Type'] }) => Component.Props<C>;
        readonly result: Schema.Codec<A, unknown>;
        readonly settle: (event: Component.Events<C>) => Option.Option<A>;
    }) =>
        Effect.contextWith((context: Context.Context<Exclude<Component.Requirements<C>, Hosted>>) =>
            Overlay.use((overlay) =>
                overlay.open<A, Component.Props<C>, Component.Events<C>>({
                    ...modal(frame),
                    result,
                    props,
                    settle,
                    content: Component.provide(content, () => Layer.succeedContext(Context.omit(KeyMap.Scope, Scope.Scope)(context))),
                }),
            ),
        ),
    layer: Layer.mergeAll(Confirm.toLayer(implement(Confirm.open)), Prompt.toLayer(implement(Prompt.open)), Choose.toLayer(implement(Choose.open))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialog };
