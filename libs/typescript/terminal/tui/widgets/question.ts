import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Effect, Option, Schema, UndefinedOr } from 'effect';
import { UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';
import { choiceRow } from '#/widgets/choice-row';

// --- [TYPES] ---------------------------------------------------------------------------

const Choice = Schema.Struct({ label: Schema.String, tone: Schema.optional(ColorScheme.Tone) });

const Message = UiSchema.TaggedEnum({ Focused: { index: Schema.Int }, Chosen: { index: Schema.Int } });

interface Question<Value> extends Schema.Struct.Type<typeof TuiOverlay.Presentation.fields> {
    readonly title?: string | undefined;
    readonly body: string;
    readonly choices: Array.NonEmptyReadonlyArray<typeof Choice.Type & { readonly value: Value }>;
    readonly focus?: number | undefined;
    readonly dismissed?: Value | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const component = OpenTui.component({ name: 'Question', props: Schema.Struct({ body: Schema.String, choices: Schema.NonEmptyArray(Choice), focus: Schema.Int }), model: Schema.Int, message: Message, events: Message.cases.Chosen, reads: TuiTheme.reads }).make({
    init: ({ props }) => props.focus,
    update: ($, message) => Message.match(message, { Focused: ({ index }) => index, Chosen: (event) => $.emit(event) }),
    subscriptions: ({ model, props }) => [
        TuiKeymap.subscribe([
            ...TuiKeymap.traverse(
                Array.map(props.choices, (_, index) => index),
                model,
                { to: (index) => Message.Focused({ index }), along: ['next', 'previous', 'right', 'left'] },
            ),
            { on: 'accept', message: Message.Chosen({ index: model }), title: props.choices[model]?.label },
        ]),
    ],
    view: (h, highlighted) => {
        const theme = TuiTheme.from(h.reads);
        return h.box
            .style({ ...theme.stack('column', 'item'), alignItems: 'flex-end' })
            .children(h.text.style({ ...theme.text(), wrapMode: 'word', maxWidth: theme.measure, alignSelf: 'flex-start' }).children(h.props.body), choiceRow(h, theme, { choices: h.props.choices, highlighted, focused: true, choose: (index) => Message.Chosen({ index }) }));
    },
});

const TuiQuestion = Object.assign(component, {
    Choice,
    open: <const Value>({
        title,
        body,
        choices,
        dismissed,
        focus = Math.max(
            0,
            choices.findLastIndex(({ tone }) => tone !== 'danger'),
        ),
        kind,
        placement,
    }: Question<Value>): Effect.Effect<Value, never, TuiOverlay> =>
        TuiOverlay.use((overlay) => overlay.open({ kind, placement, box: { title }, content: component, props: { body, choices, focus }, resolve: ({ index }) => Option.map(Array.get(choices, index), ({ value }) => value), close: UndefinedOr.map(dismissed, Effect.succeedSome) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiQuestion };
