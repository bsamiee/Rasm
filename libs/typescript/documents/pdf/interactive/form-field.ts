import type { CheckboxOptions, DropdownOptions, ListboxOptions, RadioGroupOptions, SignatureFieldOptions, TextFieldOptions } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Data, Effect, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { PDFDocument, PDFObject, PDFWidget } from 'mupdf';
import { Document } from '#/document';
import { Libpdf } from '#/engines/libpdf';
import { PdfObject } from '#/engines/pdf-object';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Placed<Options, Placement = typeof Widget.Type> = Options & { readonly name: string; readonly widgets: Array.NonEmptyReadonlyArray<Placement> };

type Definition = Data.TaggedEnum<{
    Text: Placed<TextFieldOptions>;
    Checkbox: Placed<CheckboxOptions>;
    Radio: Placed<Omit<RadioGroupOptions, 'options'>, typeof Widget.Type & { readonly option: string }>;
    ComboBox: Placed<DropdownOptions>;
    ListBox: Placed<ListboxOptions>;
    Signature: SignatureFieldOptions & { readonly name: string };
}>;

const Definition = Data.taggedEnum<Definition>();

const Widget = Schema.Struct({ page: Schema.Natural, bounds: Box });

const Choices = Schema.Array(Schema.Struct({ value: Schema.String, label: Schema.String }));

const Common = { name: Schema.String, label: Schema.String, widgets: Schema.NonEmptyArray(Widget), readOnly: Schema.Boolean, required: Schema.Boolean };

const Fields = Schema.TaggedUnion({
    Text: { ...Common, value: Schema.String, maxLength: Schema.Option(Schema.Int.check(Schema.isGreaterThan(0))), multiline: Schema.Boolean, comb: Schema.Boolean, password: Schema.Boolean },
    Checkbox: { ...Common, checked: Schema.Boolean },
    Radio: { ...Common, options: Schema.Array(Schema.String), selected: Schema.Option(Schema.String) },
    ComboBox: { ...Common, options: Choices, selected: Schema.Option(Schema.String), editable: Schema.Boolean },
    ListBox: { ...Common, options: Choices, selected: Schema.Array(Schema.String), multiple: Schema.Boolean },
    Signature: { ...Common, signed: Schema.Boolean },
    Button: Common,
});

const FormField = Object.assign(Fields, {
    Definition,
    list: Effect.fn('FormField.list')((document: Document) => collected(document).pipe(Effect.map(Array.map(Struct.get('field'))), Effect.scoped)),
    fill: Effect.fn('FormField.fill')(function* (document: Document, entries: Readonly<Record<string, string | boolean | readonly string[]>>) {
        const held = Record.fromIterableBy(yield* collected(document), ({ field }) => field.name);
        const writes = yield* Effect.forEach(Record.toEntries(entries), ([name, entry]) =>
            Effect.flatMap(
                Effect.fromOption(Record.get(held, name), () => PdfError.of({ _tag: 'Missing' }, `field ${name}`)),
                ({ field, widgets }) => Effect.mapBoth(Schema.decodeEffect(accepted(field))(entry), { onFailure: PdfError.from({ _tag: 'Invalid' }, `field ${name}`), onSuccess: (value) => ({ field, widgets, value }) }),
            ),
        );
        yield* document.use('form filling', (pdf) => writes.forEach(({ field, widgets, value }) => assign(pdf, field, widgets, value)));
    }, Effect.scoped),
    reset: Effect.fn('FormField.reset')(function* (document: Document, names?: Array.NonEmptyReadonlyArray<string>) {
        const held = yield* collected(document);
        const chosen = yield* names === undefined
            ? Effect.succeed(held)
            : Effect.forEach(names, (name) =>
                  Effect.fromOption(
                      Option.liftPredicate(
                          held.filter(({ field }) => field.name === name || field.name.startsWith(`${name}.`)),
                          Array.isReadonlyArrayNonEmpty,
                      ),
                      () => PdfError.of({ _tag: 'Missing' }, `field ${name}`),
                  ),
              ).pipe(Effect.map(Array.flatten));
        yield* document.use('form reset', (pdf) => {
            const selection = pdf.newArray();
            chosen.forEach(({ widgets }) => {
                selection.push(terminal(Array.headNonEmpty(widgets)));
            });
            pdf.resetForm(selection, false);
        });
    }, Effect.scoped),
    create: Effect.fn('FormField.create')(function* (document: Document, definitions: Array.NonEmptyReadonlyArray<Definition>) {
        const target = yield* Libpdf.load(document);
        const engine = PdfError.from({ _tag: 'Engine', engine: 'libpdf' }, 'form creation');
        const form = yield* Effect.try({ try: () => target.getOrCreateForm(), catch: engine });
        const { isAppendOnly } = form.properties;
        yield* Effect.forEach(definitions, (definition) =>
            Effect.flatMap(
                Effect.try({
                    try: () =>
                        Definition.$match(definition, {
                            Text: ({ _tag, name, widgets, ...options }) => ({ field: form.createTextField(name, options), widgets }),
                            Checkbox: ({ _tag, name, widgets, ...options }) => ({ field: form.createCheckbox(name, options), widgets }),
                            Radio: ({ _tag, name, widgets, ...options }) => ({ field: form.createRadioGroup(name, { ...options, options: Array.dedupe(widgets.map(({ option }) => option)) }), widgets }),
                            ComboBox: ({ _tag, name, widgets, ...options }) => ({ field: form.createDropdown(name, options), widgets }),
                            ListBox: ({ _tag, name, widgets, ...options }) => ({ field: form.createListbox(name, options), widgets }),
                            Signature: ({ _tag, name, ...options }) => ({ field: form.createSignatureField(name, options), widgets: [] }),
                        }),
                    catch: engine,
                }),
                ({ field, widgets }) =>
                    Effect.forEach(widgets, ({ page, bounds, ...placement }: typeof Widget.Type & { readonly option?: string }) =>
                        document.page(page).pipe(
                            Effect.map(({ user }) => bounds.transform(user)),
                            Effect.flatMap(({ x, y, width, height }) => Effect.try({ try: () => target.getPage(page)?.drawField(field, { ...placement, x, y, width, height }), catch: engine })),
                            Effect.scoped,
                        ),
                    ),
            ),
        );
        return yield* Document.open(yield* Libpdf.save(target, { incremental: isAppendOnly }), document.password === undefined ? {} : { password: document.password });
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeField = Schema.decodeUnknownEffect(Fields);

const terminal = (widget: PDFWidget): PDFObject => {
    const object = widget.getObject();
    return object.get('T').isNull() && !object.get('Parent').isNull() ? object.get('Parent') : object;
};

const states = (widget: PDFWidget): readonly string[] =>
    PdfObject.entries(widget.getObject().get('AP', 'N'))
        .map(([state]) => state)
        .filter((state) => state !== 'Off');

const choices = (widget: PDFWidget) => {
    const value = widget.getObject().getInheritable('V');
    return { options: Array.zipWith(widget.getOptions(true), widget.getOptions(false), (exported, label) => ({ value: exported, label })), values: PdfObject.items(value).map((entry) => entry.asString()) };
};

const KINDS: Partial<Record<string, (lead: PDFWidget, widgets: readonly PDFWidget[]) => { readonly _tag: (typeof Fields.Type)['_tag'] }>> = {
    text: (lead) => ({ _tag: 'Text', value: lead.getValue(), maxLength: Option.liftPredicate(lead.getMaxLen(), Number.isGreaterThan(0)) }),
    checkbox: (lead, widgets) => ({ _tag: 'Checkbox', checked: widgets.flatMap(states).includes(lead.getValue()) }),
    radiobutton: (lead, widgets) => {
        const options = Array.dedupe(widgets.flatMap(states));
        return { _tag: 'Radio', options, selected: Option.liftPredicate(lead.getValue(), (value) => options.includes(value)) };
    },
    combobox: (lead) => {
        const { options, values } = choices(lead);
        return { _tag: 'ComboBox', options, selected: Array.head(values) };
    },
    listbox: (lead) => {
        const { options, values } = choices(lead);
        return { _tag: 'ListBox', options, selected: values };
    },
    signature: (lead) => ({ _tag: 'Signature', signed: lead.getObject().getInheritable('V').isDictionary() }),
    button: () => ({ _tag: 'Button' }),
};

const collected = Effect.fnUntraced(function* (document: Document) {
    const loaded = yield* Effect.forEach(document.indices, (index) => document.page(index));
    const placed = yield* Effect.forEach(loaded, (page) => page.use((held) => held.getWidgets().map((widget) => ({ page: page.index, widget }))));
    const read = yield* document.use('form fields', (_, { PDFWidget: flag }) =>
        Map.groupBy(placed.flat(), ({ widget }) => widget.getName())
            .values()
            .toArray()
            .filter(Array.isArrayNonEmpty)
            .flatMap((group) => {
                const widgets = Array.map(group, Struct.get('widget'));
                const lead = Array.headNonEmpty(widgets);
                return Array.fromNullishOr(KINDS[lead.getFieldType()]).map((kind) => ({
                    widgets,
                    facts: {
                        name: lead.getName(),
                        label: lead.getLabel(),
                        widgets: group.map(({ page, widget }) => ({ page, bounds: Box.fromTuple(widget.getBounds()) })),
                        ...Record.map(
                            { readOnly: flag.FIELD_IS_READ_ONLY, required: flag.FIELD_IS_REQUIRED, multiline: flag.TX_FIELD_IS_MULTILINE, password: flag.TX_FIELD_IS_PASSWORD, comb: flag.TX_FIELD_IS_COMB, editable: flag.CH_FIELD_IS_EDIT, multiple: flag.CH_FIELD_IS_MULTI_SELECT },
                            (bit) => (lead.getFieldFlags() & bit) !== 0,
                        ),
                        ...kind(lead, widgets),
                    },
                }));
            }),
    );
    return yield* Effect.forEach(read, ({ widgets, facts }) => Effect.mapBoth(decodeField(facts), { onFailure: PdfError.from({ _tag: 'Malformed' }, `field ${facts.name}`), onSuccess: (field) => ({ field, widgets }) }));
});

const accepted = Fields.matchOrElse(
    {
        Text: ({ maxLength }): Schema.Codec<string | boolean | readonly string[]> => Option.match(maxLength, { onNone: () => Schema.String, onSome: (length) => Schema.String.check(Schema.isMaxLength(length)) }),
        Checkbox: () => Schema.Boolean,
        Radio: ({ options }) => Schema.Literals(options),
        ComboBox: ({ options, editable }) => (editable ? Schema.String : Schema.Literals(options.map(Struct.get('value')))),
        ListBox: ({ options, multiple }) => {
            const item = Schema.Literals(options.map(Struct.get('value')));
            return multiple ? Schema.Union([item, Schema.Array(item)]) : item;
        },
    },
    () => Schema.Never,
);

const assign = (pdf: PDFDocument, field: typeof Fields.Type, widgets: Array.NonEmptyReadonlyArray<PDFWidget>, value: string | boolean | readonly string[]): void => {
    const lead = Array.headNonEmpty(widgets);
    const chosen = Array.ensure(value).filter(Predicate.isString);
    const [text = ''] = chosen;
    Fields.matchOrElse(
        field,
        {
            Text: () => lead.setTextValue(text),
            Checkbox: ({ checked }) => checked === value || lead.toggle(),
            Radio: ({ selected }) => widgets.filter((widget) => states(widget).includes(text) && !Option.contains(selected, text)).map((widget) => widget.toggle()),
            ComboBox: () => lead.setChoiceValue(text),
            ListBox: ({ options, multiple }) => (multiple ? PdfObject.put(terminal(lead), { V: Array.dedupe(chosen).map((option) => pdf.newString(option)), I: options.flatMap((option, index) => (chosen.includes(option.value) ? [index] : [])) }) : lead.setChoiceValue(text)),
        },
        () => undefined,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FormField };
