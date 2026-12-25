import { OpenTui } from '@effect/ui-opentui';
import { createTextAttributes } from '@opentui/core';
import { Array, Effect, Function, Match, Option, pipe, Predicate, Record, Result, Schema, SchemaAST, SchemaIssue, String, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { type Component, UiSchema, Validation } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiTheme } from '#/theme';
import { choiceRow } from '#/widgets/choice-row';

// --- [TYPES] ---------------------------------------------------------------------------

interface Field extends Pick<Validation.FieldOptions<Schema.String, Record.ReadonlyRecord<string, string>>, 'required' | 'rules'> {
    readonly label: string;
    readonly placeholder?: string | undefined;
    readonly schema?: Schema.Codec<unknown, string> | undefined;
    readonly secret?: true | undefined;
    readonly lines?: number | undefined;
    readonly choices?: Record.ReadonlyRecord<string, string> | undefined;
}

type Text<F> = F extends { readonly schema: infer S extends Schema.Codec<unknown, string> } ? S : Schema.String;

type Concealed<F> = F extends { readonly secret: true } ? Schema.RedactedFromValue<Text<F>> : Text<F>;

interface Column extends Struct.Lambda {
    (field: Field): Schema.Constraint;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly required: string } ? Concealed<this['~lambda.in']> : Schema.OptionFromOptionalKey<Concealed<this['~lambda.in']>>;
}

const Message = UiSchema.TaggedEnum({ Edited: { name: Schema.String, value: Schema.String }, Focused: { index: Schema.Int }, Submitted: {}, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const issues = SchemaIssue.makeFormatterStandardSchemaV1();

const column = Struct.lambda<Column>(({ required, secret, schema = Schema.String }) => {
    const text = secret === true ? Schema.RedactedFromValue(schema) : schema;
    return Predicate.isString(required) ? text : Schema.OptionFromOptionalKey(text);
});

const blank = Struct.lambda<Struct.Lambda & { (field: Field): Schema.optional<Schema.String>; readonly '~lambda.out': Schema.optional<Schema.String> }>(() => Schema.optional(Schema.String));

const defineForm = <const F extends Record.ReadonlyRecord<string, Field>>(fields: F, options?: Validation.Options) => {
    const record = Schema.Struct(Struct.map(fields, column));
    const decode = Schema.decodeUnknownOption(record);
    const decoders = Record.map(fields, ({ schema = Schema.String }) => Schema.decodeResult(schema));
    const rows = Record.collect(fields, (name, { schema = Schema.String, choices = {}, ...field }: Field) => {
        const { ast } = Schema.toEncoded(schema);
        const literals = (SchemaAST.isUnion(ast) ? ast.types : [ast]).filter(SchemaAST.isLiteral).map(({ literal }) => literal.toString());
        return { ...field, name, choices: literals.map((value) => ({ value, label: choices[value] ?? value })) };
    });
    const stops = Array.range(0, rows.length);
    const validation = Validation.make<Record.ReadonlyRecord<string, unknown>, string>(fields, options);
    const Event = UiSchema.TaggedEnum({ Submitted: { values: Schema.toType(record) }, Cancelled: {} });
    const Props = Schema.Struct({ submit: Schema.String, initial: Schema.optional(Schema.Struct(Struct.map(fields, blank))) });
    const validated = (form: (typeof validation.State)['Type']) =>
        validation.validate(
            form,
            Record.intersection(form.values, decoders, (text, decodeField) => AsyncResult.success(String.isEmpty(text) ? [] : decodeField(text).pipe(Result.match({ onSuccess: () => [], onFailure: ({ issue }) => issues(issue).issues.map(({ message }) => message) })))),
        );
    const component = OpenTui.component({ name: 'Form', props: Props, model: Schema.Struct({ focus: Schema.Int, form: validation.State }), message: Message, events: Event, reads: TuiTheme.reads }).make({
        init: ({ props }) => ({ focus: 0, form: validation.init({ ...Record.map(fields, () => ''), ...props.initial }) }),
        update: {
            Edited: ($, { name, value }) => $.evolve({ form: validation.change(name, value) }),
            Focused: ($, { index }) => $.evolve({ focus: index, form: Option.match(Array.get(rows, $.model.focus), { onNone: () => Function.identity, onSome: ({ name }) => (index === $.model.focus ? Function.identity : validation.blur(name)) }) }),
            Submitted: ($) => {
                const form = validation.submit($.model.form);
                const { value, fields: checked } = validated(form);
                return value.pipe(
                    Option.flatMap((values) => decode(Record.filter(values, String.isNonEmpty))),
                    Option.match({
                        onNone: () =>
                            $.evolve({
                                form,
                                focus: pipe(
                                    rows,
                                    Array.findFirstIndex(({ name }) => checked[name]?._tag === 'Invalid'),
                                    Option.getOrElse(() => $.model.focus),
                                ),
                            }),
                        onSome: (values) => $.evolve({ form }).emit(Event.Submitted({ values })),
                    }),
                );
            },
            Cancelled: ($) => $.emit(Event.Cancelled()),
        },
        subscriptions: ({ model: { focus, form }, props: { submit } }) => {
            const current = Array.get(rows, focus);
            const accept = Option.match(Array.get(rows, focus + 1), { onNone: () => ({ on: 'accept', message: Message.Submitted(), title: submit }) as const, onSome: ({ label }) => ({ on: 'accept', message: Message.Focused({ index: focus + 1 }), title: label }) as const });
            return [
                TuiKeymap.subscribe([...TuiKeymap.traverse(stops, focus, { to: (index) => Message.Focused({ index }) }), { on: 'dismiss', message: Message.Cancelled() }]),
                !Option.exists(current, ({ lines }) => lines !== undefined) && TuiKeymap.subscribe([accept]),
                ...Option.toArray(current).flatMap(({ name, choices }) =>
                    Array.match(
                        choices.map(({ value }) => value),
                        { onEmpty: () => [], onNonEmpty: (values) => [TuiKeymap.subscribe(TuiKeymap.traverse(values, form.values[name] ?? '', { to: (value) => Message.Edited({ name, value }), along: ['right', 'left'] }))] },
                    ),
                ),
            ];
        },
        view: (h, { focus, form }) => {
            const theme = TuiTheme.from(h.reads);
            const danger = theme.text('danger-text');
            const { fields: checked } = validated(form);
            return h.box.style(theme.stack('column', 'item')).children(
                rows.map(({ name, label, placeholder, secret, lines, choices }, index) => {
                    const field = checked[name];
                    const value = form.values[name] ?? '';
                    const errors = field?._tag === 'Invalid' ? field.errors : [];
                    const surface = errors.length > 0 ? theme.color('danger-tint') : undefined;
                    const style = { ...theme.field(), ...(surface !== undefined && { backgroundColor: surface, focusedBackgroundColor: surface }), ...(secret === true && { attributes: createTextAttributes({ hidden: true }), selectable: false }) };
                    const edited = ({ value: text }: { readonly value: string }) => Message.Edited({ name, value: text });
                    return h.box
                        .key(name)
                        .style({ flexDirection: 'column' })
                        .on('mousedown', Message.Focused({ index }))
                        .children(
                            h.box.style(theme.stack('row', 'inset')).children(h.text.style(theme.text(index === focus ? 'accent-text' : 'secondary', { bold: true })).children(label), field?.required === true && h.text.style(danger).children('*')),
                            Array.match(choices, {
                                onEmpty: () =>
                                    lines === undefined
                                        ? h.input
                                              .style(style)
                                              .value(value)
                                              .placeholder(placeholder ?? null)
                                              .focused(index === focus)
                                              .on('input', edited)
                                        : h.textarea
                                              .style({ ...style, height: lines, wrapMode: 'word' })
                                              .value(value)
                                              .placeholder(placeholder ?? null)
                                              .focused(index === focus)
                                              .on('input', edited)
                                              .on('submit', Message.Submitted()),
                                onNonEmpty: (some) => choiceRow(h, theme, { choices: some, highlighted: some.findIndex((choice) => choice.value === value), focused: index === focus, choose: (at) => Message.Edited({ name, value: some[at]?.value ?? value }) }),
                            }),
                            errors.map((error) =>
                                h.text
                                    .key(error)
                                    .style({ ...danger, wrapMode: 'word' })
                                    .children(error),
                            ),
                        );
                }),
                h.box.style({ alignItems: 'flex-end' }).children(choiceRow(h, theme, { choices: [{ label: h.props.submit }], highlighted: 0, focused: focus === rows.length, choose: () => Message.Submitted() })),
            );
        },
    });
    return Object.assign(component, {
        open: ({ title, kind, placement, ...props }: Component.Props<typeof component> & typeof TuiOverlay.Presentation.Type & { readonly title?: string | undefined }) =>
            TuiOverlay.use((overlay) => overlay.open({ kind, placement, box: { title, wide: true }, content: component, props, resolve: (event) => Option.some(Match.valueTags(event, { Submitted: ({ values }) => Option.some(values), Cancelled: () => Option.none() })), close: Effect.succeedSome(Option.none()) })),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineForm };
