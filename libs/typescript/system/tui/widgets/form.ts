import { OpenTui } from '@effect/ui-opentui';
import { createTextAttributes } from '@opentui/core';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Effect, Match, Option, Predicate, pipe, Record, Result, Schema, SchemaIssue, String, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { type Component, UiSchema, Validation } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Theme } from '#/theme';
import { ActionRow } from '#/widgets/action-row';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = {
    readonly label: string;
    readonly placeholder?: string | undefined;
    readonly required?: string | ((values: Record.ReadonlyRecord<string, string>) => string | false) | undefined;
    readonly rules?: readonly Validation.Rule<string, Record.ReadonlyRecord<string, string>>[] | undefined;
    readonly schema?: Schema.Codec<unknown, string> | undefined;
    readonly secret?: true | undefined;
};

type Text<F> = F extends { readonly schema: infer S extends Schema.Codec<unknown, string> } ? S : Schema.String;

type Concealed<F> = F extends { readonly secret: true } ? Schema.RedactedFromValue<Text<F>> : Text<F>;

interface Column extends Struct.Lambda {
    (field: Field): Schema.Constraint;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly required: string } ? Concealed<this['~lambda.in']> : Schema.OptionFromOptionalKey<Concealed<this['~lambda.in']>>;
}

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Edited: { name: Schema.String, value: Schema.String }, Blurred: { name: Schema.String }, Focused: { index: Schema.Int }, Submitted: {}, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const issues = SchemaIssue.makeFormatterStandardSchemaV1();

const column = Struct.lambda<Column>(({ required, secret, schema = Schema.String }) => {
    const text = secret === true ? Schema.RedactedFromValue(schema) : schema;
    return Predicate.isString(required) ? text : Schema.OptionFromOptionalKey(text);
});

const blank = Struct.lambda<Struct.Lambda & { (field: Field): Schema.optionalKey<Schema.String>; readonly '~lambda.out': Schema.optionalKey<Schema.String> }>(() => Schema.optionalKey(Schema.String));

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = <const F extends Record.ReadonlyRecord<string, Field>>(fields: F, options?: Validation.Options) => {
    const record = Schema.Struct(Struct.map(fields, column));
    const validation = Validation.make<Record.ReadonlyRecord<string, unknown>, string>(fields, options);
    const stops = Array.range(0, Record.size(fields));
    const labels = Record.collect(fields, (_, { label }) => label);
    const Event = UiSchema.TaggedEnum({ Submitted: { values: Schema.toType(record) }, Cancelled: {} });
    const validated = (form: (typeof validation.State)['Type']) =>
        validation.validate(
            form,
            Record.intersection(form.values, fields, (text, { schema = Schema.String }) =>
                AsyncResult.success(
                    String.isEmpty(text)
                        ? []
                        : Schema.decodeResult(schema)(text).pipe(
                              Result.match({
                                  onSuccess: () => [],
                                  onFailure: ({ issue }) => Array.map(issues(issue).issues, ({ message }) => message),
                              }),
                          ),
                ),
            ),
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
        subscriptions: ({ model: { focus }, props: { submit } }) => [
            KeyMap.subscribe([
                ...KeyMap.traverse(stops, focus, { to: (index) => Message.Focused({ index }) }),
                Option.match(Array.get(labels, focus + 1), {
                    onNone: () => ({ on: 'accept', message: Message.Submitted(), desc: submit }) as const,
                    onSome: (next) => ({ on: 'accept', message: Message.Focused({ index: focus + 1 }), desc: next }) as const,
                }),
                { on: 'dismiss', message: Message.Cancelled() },
            ]),
        ],
        view: (h, { focus, form }) => {
            const { theme } = h.reads;
            const { ground, submit } = h.props;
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
                ActionRow(h, { props: { labels: [submit], selected: 0, focused: focus === Array.lastNonEmpty(stops), ground }, onEmit: () => Message.Submitted() }),
            );
        },
    });
};

const Form = {
    make,
    run: <const F extends Record.ReadonlyRecord<string, Field>>({
        fields,
        mode,
        errors,
        submit,
        initial,
        title,
        placement,
    }: Omit<Component.Props<ReturnType<typeof make<F>>>, 'ground'> & Validation.Options & { readonly fields: F; readonly title?: string | undefined; readonly placement?: (typeof Overlay.Placement)['Type'] | undefined }) => {
        const form = make(fields, { mode, errors });
        return Overlay.use((overlay) => overlay.open({ frame: { title }, placement, content: form, props: ({ ground }) => ({ submit, initial, ground }), result: form.events, settle: Option.some, close: () => Effect.succeedSome({ _tag: 'Cancelled' as const }) })).pipe(
            Effect.map((event) => Match.valueTags(event, { Submitted: ({ values }) => Option.some(values), Cancelled: () => Option.none() })),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Form };
