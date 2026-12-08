import { OpenTui } from '@effect/ui-opentui';
import { createTextAttributes } from '@opentui/core';
import { ColorScheme } from '@rasm/color/scheme';
import { Array, Effect, Match, Option, Predicate, pipe, Record, Result, Schema, SchemaIssue, String, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { type Component, UiSchema, Validation } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';
import { Dialog } from '#/widgets/dialog';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = {
    readonly label: string;
    readonly placeholder?: string | undefined;
    readonly required?: string | ((values: Record.ReadonlyRecord<string, string>) => string | false) | undefined;
    readonly rules?: ReadonlyArray<Validation.Rule<string, Record.ReadonlyRecord<string, string>>> | undefined;
    readonly schema?: Schema.Codec<unknown, string> | undefined;
    readonly secret?: true | undefined;
};

type Text<F> = F extends { readonly schema: infer S extends Schema.Codec<unknown, string> } ? S : Schema.String;

type Concealed<F> = F extends { readonly secret: true } ? Schema.RedactedFromValue<Text<F>> : Text<F>;

interface Column extends Struct.Lambda {
    (field: Field): Schema.Constraint;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly required: string } ? Concealed<this['~lambda.in']> : Schema.OptionFromOptionalKey<Concealed<this['~lambda.in']>>;
}

interface Blank extends Struct.Lambda {
    (field: Field): Schema.optionalKey<Schema.String>;
    readonly '~lambda.out': Schema.optionalKey<Schema.String>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const STEPS = { next: 1, previous: -1 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Edited: { name: Schema.String, value: Schema.String }, Blurred: { name: Schema.String }, Focused: { index: Schema.Int }, Submitted: {}, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const issues = SchemaIssue.makeFormatterStandardSchemaV1();

const column = Struct.lambda<Column>(({ required, secret, schema = Schema.String }) => {
    const text = secret === true ? Schema.RedactedFromValue(schema) : schema;
    return Predicate.isString(required) ? text : Schema.OptionFromOptionalKey(text);
});

const blank = Struct.lambda<Blank>(() => Schema.optionalKey(Schema.String));

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = <const F extends Record.ReadonlyRecord<string, Field>>(fields: F, options?: Validation.Options) => {
    const record = Schema.Struct(Struct.map(fields, column));
    const validation = Validation.make<Record.ReadonlyRecord<string, unknown>, string>(fields, options);
    const stops = Array.range(0, Record.size(fields));
    const Event = UiSchema.TaggedEnum({ Submitted: { values: Schema.toType(record) }, Cancelled: {} });
    const validated = (form: (typeof validation.State)['Type']) =>
        validation.validate(
            form,
            Record.intersection(form.values, fields, (text, { schema = Schema.String }) => Schema.decodeUnknownResult(schema)(text).pipe(Result.match({ onSuccess: () => [], onFailure: ({ issue }) => Array.map(issues(issue).issues, ({ message }) => message) }), AsyncResult.success)),
        );
    return OpenTui.component({
        name: 'Form',
        props: Schema.Struct({ submit: Schema.String, initial: Schema.optional(Schema.Struct(Struct.map(fields, blank))), ground: Schema.optional(ColorScheme.Ground) }),
        model: Schema.Struct({ focus: Schema.Int, form: validation.State }),
        message: Message,
        events: Event,
        reads: { theme: Theme.shared },
    }).make({
        init: ($) => ({ focus: 0, form: validation.init({ ...Record.map(fields, () => ''), ...$.props.initial }) }),
        update: {
            Edited: ($, { name, value }) => $.evolve({ form: validation.change(name, value) }),
            Blurred: ($, { name }) => $.evolve({ form: validation.blur(name) }),
            Focused: ($, { index }) => $.evolve({ focus: index }),
            Submitted: ($) => {
                const tried = validation.submit($.model.form);
                const checked = validated(tried);
                return checked.value.pipe(
                    Option.flatMap((values) => Schema.decodeUnknownOption(record)(Record.filter(values, String.isNonEmpty))),
                    Option.match({
                        onNone: () =>
                            $.evolve({
                                form: tried,
                                focus: pipe(
                                    checked.fields,
                                    Record.values,
                                    Array.findFirstIndex(Predicate.isTagged('Invalid')),
                                    Option.getOrElse(() => $.model.focus),
                                ),
                            }),
                        onSome: (values) => $.evolve({ form: tried }).emit(Event.Submitted({ values })),
                    }),
                );
            },
            Cancelled: ($) => $.emit(Event.Cancelled()),
        },
        subscriptions: ({ model: { focus } }) => [
            KeyMap.subscribe([
                ...Record.collect(STEPS, (on, step) => ({ on, message: Message.Focused({ index: KeyMap.cycle(stops, focus, step) }) })),
                { on: 'accept', message: focus < Array.lastNonEmpty(stops) - 1 ? Message.Focused({ index: focus + 1 }) : Message.Submitted() },
                { on: 'dismiss', message: Message.Cancelled() },
            ]),
        ],
        view: (h, { focus, form }) => {
            const { theme } = h.reads;
            const { ground, submit } = h.props;
            const action = theme.row({ ground, selected: true, focused: focus === Array.lastNonEmpty(stops) });
            return h.box.style(theme.stack('column', 'item')).children(
                pipe(
                    Record.intersection(fields, validated(form).fields, (spec, field) => ({ ...spec, field })),
                    Record.toEntries,
                    Array.map(([name, row], index) => {
                        const { label, placeholder, secret, field } = row;
                        return h.box
                            .key(name)
                            .style({ flexDirection: 'column' })
                            .on('mousedown', Message.Focused({ index }))
                            .children(
                                h.box.style(theme.stack('row', 'inset')).children(h.text.style(theme.text(index === focus ? 'accent' : 'secondary', { ground, emphasis: { bold: true } })).children(label), field.required && h.text.style(theme.text('danger', { ground })).children('*')),
                                h.box.style({ flexDirection: 'row' }).children(
                                    h.input
                                        .style({
                                            ...theme.field(ground),
                                            ...(Predicate.isTagged(field, 'Invalid') ? { backgroundColor: theme.color('dangerSurface', ground), focusedBackgroundColor: theme.color('dangerSurface', ground) } : {}),
                                            ...(secret === true ? { attributes: createTextAttributes({ hidden: true }), selectable: false } : {}),
                                            flexGrow: 1,
                                            flexShrink: 1,
                                            flexBasis: Theme.measure,
                                        })
                                        .value(field.value)
                                        .placeholder(placeholder ?? null)
                                        .focused(index === focus)
                                        .on('input', ({ value }) => Message.Edited({ name, value }))
                                        .on('blur', () => Message.Blurred({ name })),
                                ),
                                Predicate.isTagged(field, 'Invalid') &&
                                    field.errors.map((error) =>
                                        h.text
                                            .key(error)
                                            .style({ ...theme.text('danger', { ground }), wrapMode: 'word' })
                                            .children(error),
                                    ),
                            );
                    }),
                ),
                h.box.style({ ...theme.stack('row', 'item'), justifyContent: 'flex-end' }).children(
                    h.box
                        .style({ ...action.box, ...theme.inset('inset') })
                        .on('mousedown', Message.Submitted())
                        .children(h.text.style(action.text).children(submit)),
                ),
            );
        },
    });
};

const Form = {
    make,
    run: <const F extends Record.ReadonlyRecord<string, Field>>({ fields, mode, errors, submit, initial, ...frame }: Omit<Parameters<typeof Dialog.custom>[0], 'content' | 'props' | 'result' | 'settle'> & Omit<Component.Props<ReturnType<typeof make<F>>>, 'ground'> & Validation.Options & { readonly fields: F }) => {
        const form = make(fields, { mode, errors });
        return Dialog.custom({ ...frame, content: form, props: ({ ground }) => ({ submit, initial, ground }), result: form.events, settle: Option.some }).pipe(Effect.map((event) => Match.valueTags(event, { Submitted: ({ values }) => Option.some(values), Cancelled: () => Option.none() })));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Form };
