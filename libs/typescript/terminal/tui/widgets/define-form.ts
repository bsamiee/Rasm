import { OpenTui, OpenTuiCommand } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Function, Option, pipe, Predicate, Record, Result, Schema, SchemaAST, SchemaIssue, String, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, UiSchema, Validation } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';
import { TuiList } from '#/widgets/list';

// --- [VALUES] --------------------------------------------------------------------------

const BODY = OpenTui.ref('form-body', 'scrollbox');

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

type FieldValue<F> = F extends { readonly secret: true } ? Schema.RedactedFromValue<Text<F>> : Text<F>;

interface FieldSchema extends Struct.Lambda {
    (field: Field): Schema.Constraint;
    readonly '~lambda.out': this['~lambda.in'] extends { readonly required: string } ? FieldValue<this['~lambda.in']> : Schema.OptionFromOptionalKey<FieldValue<this['~lambda.in']>>;
}

const Answer = Schema.Struct({ label: Schema.String, detail: Schema.optional(Schema.String), keywords: Schema.String.pipe(Schema.Array, Schema.optional), tone: Schema.optional(ColorScheme.Tone), ...Struct.Record(['checked', 'disabled'], Schema.optional(Schema.Boolean)) });

const Message = UiSchema.TaggedEnum({ Edited: { name: Schema.String, value: Schema.String }, Focused: { index: Schema.Int }, Scrolled: { pages: Schema.Finite }, Submitted: {}, Answered: { index: Schema.Int }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const issues = SchemaIssue.makeFormatterStandardSchemaV1();

const column = Struct.lambda<FieldSchema>(({ required, secret, schema = Schema.String }) => {
    const text = secret === true ? Schema.RedactedFromValue(schema) : schema;
    return Predicate.isString(required) ? text : Schema.OptionFromOptionalKey(text);
});

const optionalText = Struct.lambda<Struct.Lambda & { (field: Field): Schema.optional<Schema.String>; readonly '~lambda.out': Schema.optional<Schema.String> }>(() => Schema.optional(Schema.String));

const toListItems = Function.memoize((answers: readonly (typeof Answer.Type)[]) => answers.map(({ tone: _, ...answer }, index) => ({ ...answer, id: String.String(index) })));

const defineForm = <const F extends Record.ReadonlyRecord<string, Field>>(fields: F, options?: Validation.Options) => {
    const record = Schema.Struct(Struct.map(fields, column));
    const decode = Schema.decodeUnknownOption(record);
    const decoders = Record.map(fields, ({ schema = Schema.String }) => Schema.decodeResult(schema));
    const rows = Record.collect(fields, (name, { schema = Schema.String, choices = {}, ...field }: Field) => {
        const { ast } = Schema.toEncoded(schema);
        const literals = (SchemaAST.isUnion(ast) ? ast.types : [ast]).filter(SchemaAST.isLiteral).map(({ literal }) => literal.toString());
        return { ...field, name, choices: literals.map((id) => ({ id, label: choices[id] ?? id })) };
    });
    const validation = Validation.make<Record.ReadonlyRecord<string, unknown>, string>(fields, options);
    const Event = UiSchema.TaggedEnum({ Submitted: { values: Schema.toType(record) }, Answered: { index: Schema.Int }, Cancelled: {} });
    const Props = Schema.Struct({
        description: Schema.optional(Schema.String),
        initial: Schema.optional(Schema.Struct(Struct.map(fields, optionalText))),
        answers: Schema.optional(Schema.Array(Answer)),
        filter: Schema.optional(Schema.Struct(Struct.Record(['placeholder', 'empty'], Schema.optional(Schema.String)))),
        layout: Schema.optional(Schema.Literals(['row', 'list'])),
        submit: Schema.optional(Schema.String),
        focus: Schema.optional(Schema.Int),
    });
    const stopsOf = ({ answers = [], filter, layout = filter === undefined ? 'row' : 'list', submit }: (typeof Props)['Type']) => {
        const isList = layout === 'list';
        const controls = [...rows.keys(), ...(isList ? [rows.length] : [])];
        const start = controls.length;
        const buttons: readonly { readonly label: string; readonly message: typeof Message.Type; readonly tone?: (typeof ColorScheme.Tone)['Type'] | undefined; readonly disabled?: boolean | undefined }[] = [
            ...(isList ? [] : answers.map((answer, index) => ({ ...answer, message: Message.Answered({ index }) }))),
            ...Array.fromNullishOr(submit).map((label) => ({ label, message: Message.Submitted() })),
        ];
        const pressable = buttons.flatMap(({ disabled }, index) => (disabled === true ? [] : [start + index]));
        return { isList, start, buttons, pressable, stops: [...controls, ...pressable] };
    };
    const validate = (form: (typeof validation.State)['Type']) =>
        validation.validate(
            form,
            Record.intersection(form.values, decoders, (text, decodeField) => AsyncResult.success(String.isEmpty(text) ? [] : decodeField(text).pipe(Result.match({ onSuccess: () => [], onFailure: ({ issue }) => issues(issue).issues.map(({ message }) => message) })))),
        );
    return OpenTui.component({ name: 'Form', props: Props, model: Schema.Struct({ focus: Schema.Int, form: validation.State }), message: Message, events: Event, reads: { ...TuiTheme.reads, viewport: TuiScreen.shared.viewport } }).make({
        init: ({ props }) => {
            const { isList, start, buttons } = stopsOf(props);
            const opening = isList ? undefined : props.focus;
            const safe = buttons.findIndex(({ tone, disabled }) => tone !== 'danger' && disabled !== true);
            return { focus: start > 0 && opening === undefined ? 0 : start + (opening ?? Math.max(0, safe)), form: validation.init({ ...Record.map(fields, () => ''), ...props.initial }) };
        },
        update: {
            Edited: ($, { name, value }) => $.evolve({ form: validation.change(name, value) }),
            Focused: ($, { index }) => $.evolve({ focus: index, form: Option.match(Array.get(rows, $.model.focus), { onNone: () => Function.identity, onSome: ({ name }) => (index === $.model.focus ? Function.identity : validation.blur(name)) }) }),
            Scrolled: ($, { pages }) => $.run(OpenTuiCommand.ScrollBy.make({ ref: BODY, delta: Math.round(pages * $.reads.viewport.height) }).pipe(Command.asNoop)),
            Submitted: ($) => {
                const form = validation.submit($.model.form);
                const { value, fields: fieldStates } = validate(form);
                return value.pipe(
                    Option.flatMap((values) => decode(Record.filter(values, String.isNonEmpty))),
                    Option.match({
                        onNone: () =>
                            $.evolve({
                                form,
                                focus: pipe(
                                    rows,
                                    Array.findFirstIndex(({ name }) => fieldStates[name]?._tag === 'Invalid'),
                                    Option.getOrElse(() => $.model.focus),
                                ),
                            }),
                        onSome: (values) => $.evolve({ form }).emit(Event.Submitted({ values })),
                    }),
                );
            },
            Answered: ($, answer) => $.emit(answer),
            Cancelled: ($) => $.emit(Event.Cancelled()),
        },
        subscriptions: ({ model: { focus }, props }) => {
            const { start, buttons, pressable, stops } = stopsOf(props);
            const move = { message: (index: number) => Message.Focused({ index }) };
            const current = Array.get(rows, focus);
            const pressedButton = Array.findFirst(buttons, ({ message }, index) => (Option.isSome(current) ? message._tag === 'Submitted' : start + index === focus));
            const accept = Option.match(Array.get(rows, focus + 1), { onNone: () => Option.map(pressedButton, ({ message, label }) => ({ on: 'accept', message, title: label }) as const), onSome: ({ label }) => Option.some({ on: 'accept', message: Message.Focused({ index: focus + 1 }), title: label } as const) });
            return [
                TuiKeymap.subscribe([{ on: 'dismiss', message: Message.Cancelled() }]),
                TuiKeymap.subscribe(
                    [
                        { on: 'pageDown', message: Message.Scrolled({ pages: 0.5 }) },
                        { on: 'pageUp', message: Message.Scrolled({ pages: -0.5 }) },
                    ],
                    'fallback',
                ),
                Array.isReadonlyArrayNonEmpty(stops) && TuiKeymap.subscribe(TuiKeymap.navigationShortcuts(stops, focus, move)),
                focus >= start && Array.isReadonlyArrayNonEmpty(pressable) && TuiKeymap.subscribe(TuiKeymap.navigationShortcuts(pressable, focus, { ...move, directions: ['right', 'left'] })),
                Option.match(current, { onNone: () => true, onSome: ({ choices, lines }) => lines === undefined && choices.length === 0 }) && Option.isSome(accept) && TuiKeymap.subscribe([accept.value]),
            ];
        },
        view: (h, { focus, form }) => {
            const theme = TuiTheme.from(h.reads);
            const danger = theme.text('danger-text');
            const { fields: fieldStates } = validate(form);
            const { description, answers = [], filter, focus: opening } = h.props;
            const { isList, start, buttons } = stopsOf(h.props);
            const step = theme.stack('column', 'item');
            const control = ({ name, required, placeholder, secret, lines, choices }: (typeof rows)[number], index: number, invalid: boolean) => {
                const value = form.values[name] ?? '';
                const surface = invalid ? { backgroundColor: theme.color('danger-tint'), focusedBackgroundColor: theme.color('danger-tint') } : {};
                const style = { ...theme.field(), ...surface };
                const edited = ({ value: text }: { readonly value: string }) => Message.Edited({ name, value: text });
                const next = Message.Focused({ index: Math.min(index + 1, start + buttons.length - 1) });
                return Array.match(choices, {
                    onNonEmpty: (items) =>
                        TuiList(h, {
                            key: name,
                            props: { items, framed: false, multiple: true, singleClickActivate: true, focused: index === focus, initial: { highlighted: value }, state: { selected: Array.filter([value], String.isNonEmpty) } },
                            onEmit: { Selected: ({ ids }) => Message.Edited({ name, value: ids.at(-1) ?? (Predicate.isString(required) ? value : '') }), Activated: ({ item }) => (item.id === value ? next : Message.Edited({ name, value: item.id })), Highlighted: () => undefined, Queried: () => undefined },
                        }),
                    onEmpty: () =>
                        lines === undefined
                            ? h.input
                                  .style({ ...style, selectable: secret !== true })
                                  .prop('mask', secret === true ? theme.glyphs.mask : undefined)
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
                });
            };
            const footer =
                buttons.length > 0 &&
                h.box.style({ flexDirection: 'row', flexWrap: 'wrap', columnGap: theme.space('item').x, justifyContent: 'flex-end', flexShrink: 0 }).children(
                    buttons.map(({ label, message, tone, disabled = false }, index) => {
                        const { box, text, mark } = theme.row({ highlighted: start + index === focus, focused: true, disabled, tone });
                        return h.box
                            .key(index.toString())
                            .onMount(TuiScreen.reveal({ active: start + index === focus }))
                            .style({ ...box, ...theme.inset('inset'), flexShrink: 0 })
                            .prop('clicks', true)
                            .on('mouseup', () => (disabled ? undefined : message))
                            .children(h.text.style({ ...text, selectable: false }).children(disabled ? `${mark} ${label}` : label));
                    }),
                );
            const docked = buttons.length <= h.reads.viewport.height / 2;
            return h.box.style({ ...step, flexShrink: 1 }).children(
                (description !== undefined || rows.length > 0 || !docked) &&
                    h.scrollbox
                        .style({ ...theme.scroll(), focusable: false, flexGrow: 0, contentOptions: { flexDirection: 'column', gap: theme.space('item').y }, flexShrink: 1 })
                        .ref(BODY)
                        .children(
                            description !== undefined && h.text.style({ ...theme.text(), wrapMode: 'word', flexShrink: 0 }).children(description),
                            rows.map((row, index) => {
                                const field = fieldStates[row.name];
                                const errors = field?._tag === 'Invalid' ? field.errors : [];
                                return h.box
                                    .key(row.name)
                                    .style({ flexDirection: 'column', flexShrink: 0 })
                                    .on('mousedown', Message.Focused({ index }))
                                    .onMount(TuiScreen.reveal({ active: index === focus }))
                                    .children(
                                        h.box.style(theme.stack('row', 'inset')).children(h.text.style(theme.text(index === focus ? 'accent-text' : 'secondary', { bold: true })).children(row.label), field?.required === true && h.text.style(danger).children('*')),
                                        control(row, index, errors.length > 0),
                                        errors.map((error) =>
                                            h.text
                                                .key(error)
                                                .style({ ...danger, wrapMode: 'word' })
                                                .children(error),
                                        ),
                                    );
                            }),
                            !docked && footer,
                        ),
                isList &&
                    TuiList(h, {
                        props: { items: toListItems(answers), filter, empty: filter?.empty, framed: false, focused: focus === rows.length, singleClickActivate: true, initial: { highlighted: opening?.toString() } },
                        onEmit: { Activated: ({ item }) => Message.Answered({ index: Number(item.id) }), Highlighted: () => undefined, Selected: () => undefined, Queried: () => undefined },
                    }),
                docked && footer,
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineForm };
