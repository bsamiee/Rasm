import type { CheckboxOptions, DropdownOptions, ListboxOptions, RadioGroupOptions, SignatureFieldOptions, TextFieldOptions } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Data, Effect, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { Color, ColorSpace, PDFDocument, PDFObject, PDFWidget } from 'mupdf';
import type { PdfDocument } from '#/document';
import { Libpdf } from '#/engines/libpdf';
import type { Mupdf } from '#/engines/mupdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/object';

// --- [VALUES] --------------------------------------------------------------------------

const AUTOMATIC_SIZE = 12;
const LEADING = 1.2;
const SELECTED: [number, number, number] = [0.6, 0.757, 0.855];

// --- [TYPES] ---------------------------------------------------------------------------

type WithWidgets<Options, Placement = typeof Widget.Type> = Options & { readonly name: string; readonly widgets: Array.NonEmptyReadonlyArray<Placement> };

type Definition = Data.TaggedEnum<{
    Text: WithWidgets<TextFieldOptions>;
    Checkbox: WithWidgets<CheckboxOptions>;
    Radio: WithWidgets<Omit<RadioGroupOptions, 'options'>, typeof Widget.Type & { readonly option: string }>;
    ComboBox: WithWidgets<DropdownOptions>;
    ListBox: WithWidgets<ListboxOptions>;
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
    list: Effect.fn('FormField.list')((document: PdfDocument) => readFields(document).pipe(Effect.map(Array.map(Struct.get('field'))), Effect.scoped)),
    fill: Effect.fn('FormField.fill')(function* (document: PdfDocument, entries: Readonly<Record<string, string | boolean | readonly string[]>>) {
        const fields = Record.fromIterableBy(yield* readFields(document), ({ field }) => field.name);
        const writes = yield* Effect.forEach(Record.toEntries(entries), ([name, entry]) =>
            Effect.flatMap(
                Effect.fromOption(Record.get(fields, name), () => PdfError.of({ _tag: 'Missing' }, `field ${name}`)),
                ({ field, widgets }) => Effect.mapBoth(Schema.decodeEffect(valueSchema(field))(entry), { onFailure: PdfError.from({ _tag: 'Invalid' }, `field ${name}`), onSuccess: (value) => ({ field, widgets, value }) }),
            ),
        );
        yield* document.use('form filling', (pdf, library, own) =>
            writes.forEach(({ field, widgets, value }) => {
                assign(pdf, field, widgets, value);
                [field].filter(Fields.guards.ListBox).forEach(({ options }) => {
                    widgets.forEach((widget) => drawChoices(widget, options, new Set(Array.ensure(value)), library, own));
                });
            }),
        );
    }, Effect.scoped),
    reset: Effect.fn('FormField.reset')(function* (document: PdfDocument, names?: Array.NonEmptyReadonlyArray<string>) {
        const fields = yield* readFields(document);
        const targets = yield* names === undefined
            ? Effect.succeed(fields)
            : Effect.forEach(names, (name) =>
                  Effect.fromOption(
                      Option.liftPredicate(
                          fields.filter(({ field }) => field.name === name || field.name.startsWith(`${name}.`)),
                          Array.isReadonlyArrayNonEmpty,
                      ),
                      () => PdfError.of({ _tag: 'Missing' }, `field ${name}`),
                  ),
              ).pipe(Effect.map(Array.flatten));
        yield* document.use('form reset', (pdf) => {
            const selection = pdf.newArray();
            targets.forEach(({ widgets }) => {
                selection.push(terminalField(Array.headNonEmpty(widgets)));
            });
            pdf.resetForm(selection, false);
        });
    }, Effect.scoped),
    create: Effect.fn('FormField.create')(function* (document: PdfDocument, definitions: Array.NonEmptyReadonlyArray<Definition>) {
        const target = yield* Libpdf.load(document);
        const engine = PdfError.from({ _tag: 'Failed', engine: 'libpdf' }, 'form creation');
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
        yield* document.adopt(yield* Libpdf.save(target, { incremental: isAppendOnly }));
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeField = Schema.decodeUnknownEffect(Fields);

const terminalField = (widget: PDFWidget): PDFObject => {
    const object = widget.getObject();
    return object.get('T').isNull() && !object.get('Parent').isNull() ? object.get('Parent') : object;
};

const readStates = (widget: PDFWidget): readonly string[] =>
    PdfObject.entries(widget.getObject().get('AP', 'N'))
        .map(([state]) => state)
        .filter((state) => state !== 'Off');

const readChoices = (widget: PDFWidget) => {
    const value = widget.getObject().getInheritable('V');
    return { options: Array.zipWith(widget.getOptions(true), widget.getOptions(false), (exported, label) => ({ value: exported, label })), values: PdfObject.items(value).map((entry) => entry.asString()) };
};

const KINDS: Partial<Record<string, (lead: PDFWidget, widgets: readonly PDFWidget[]) => { readonly _tag: (typeof Fields.Type)['_tag'] }>> = {
    text: (lead) => ({ _tag: 'Text', value: lead.getValue(), maxLength: Option.liftPredicate(lead.getMaxLen(), Number.isGreaterThan(0)) }),
    checkbox: (lead, widgets) => ({ _tag: 'Checkbox', checked: widgets.flatMap(readStates).includes(lead.getValue()) }),
    radiobutton: (lead, widgets) => {
        const options = Array.dedupe(widgets.flatMap(readStates));
        return { _tag: 'Radio', options, selected: Option.liftPredicate(lead.getValue(), (value) => options.includes(value)) };
    },
    combobox: (lead) => {
        const { options, values } = readChoices(lead);
        return { _tag: 'ComboBox', options, selected: Array.head(values) };
    },
    listbox: (lead) => {
        const { options, values } = readChoices(lead);
        return { _tag: 'ListBox', options, selected: values };
    },
    signature: (lead) => ({ _tag: 'Signature', signed: lead.getObject().getInheritable('V').isDictionary() }),
    button: () => ({ _tag: 'Button' }),
};

const readFields = Effect.fnUntraced(function* (document: PdfDocument) {
    const loaded = yield* Effect.forEach(document.indices, (index) => document.page(index));
    const pageWidgets = yield* Effect.forEach(loaded, (page) => page.use((handle) => handle.getWidgets().map((widget) => ({ page: page.index, widget }))));
    const read = yield* document.use('form fields', (_, { PDFWidget: flag }) =>
        Map.groupBy(pageWidgets.flat(), ({ widget }) => widget.getName())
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

const valueSchema = Fields.matchOrElse(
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
    const selections = Array.ensure(value).filter(Predicate.isString);
    const [text = ''] = selections;
    Fields.matchOrElse(
        field,
        {
            Text: () => lead.setTextValue(text),
            Checkbox: ({ checked }) => checked === value || lead.toggle(),
            Radio: ({ selected }) => widgets.filter((widget) => readStates(widget).includes(text) && !Option.contains(selected, text)).map((widget) => widget.toggle()),
            ComboBox: () => lead.setChoiceValue(text),
            ListBox: ({ options, multiple }) => PdfObject.put(terminalField(lead), { V: multiple ? Array.dedupe(selections).map((option) => pdf.newString(option)) : pdf.newString(text), I: options.flatMap((option, index) => (selections.includes(option.value) ? [index] : [])) }),
        },
        () => undefined,
    );
};

const drawChoices = (widget: PDFWidget, options: typeof Choices.Type, selected: ReadonlySet<unknown>, { ColorSpace: spaces, DisplayList, DisplayListDevice, Font, Matrix, Path, StrokeState, Text }: Mupdf['library'], own: Parameters<Parameters<PdfDocument['use']>[1]>[2]): void => {
    const object = widget.getObject();
    const [left = 0, bottom = 0, right = 0, top = 0] = PdfObject.elements(object.get('Rect')).map((edge) => edge.asNumber());
    const width = Math.abs(right - left);
    const height = Math.abs(top - bottom);
    const { size, color } = widget.getDefaultAppearance();
    const em = size === 0 ? AUTOMATIC_SIZE : size;
    const inks = new Map<number, (parts: readonly number[]) => readonly [ColorSpace, Color]>([
        [1, ([gray = 0]) => [spaces.DeviceGray, [gray]]],
        [3, ([red = 0, green = 0, blue = 0]) => [spaces.DeviceRGB, [red, green, blue]]],
        [4, ([cyan = 0, magenta = 0, yellow = 0, black = 0]) => [spaces.DeviceCMYK, [cyan, magenta, yellow, black]]],
    ]);
    const first = options.findIndex(({ value }) => selected.has(value));
    const visible = Math.max(1, Math.floor(height / (em * LEADING)));
    const start = Number.clamp(first, { minimum: 0, maximum: Math.max(0, options.length - visible) });
    const list = own(new DisplayList([0, 0, width, height]));
    const device = own(new DisplayListDevice(list));
    const area = (from: number, to: number) => {
        const path = own(new Path());
        path.rect(0, from, width, to);
        return path;
    };
    const readTint = (key: 'BG' | 'BC') => {
        const parts = PdfObject.elements(object.get('MK', key)).map((part) => part.asNumber());
        return Array.fromNullishOr(inks.get(parts.length)?.(parts));
    };
    const [space, ink] = inks.get(color.length)?.(color) ?? [spaces.DeviceGray, [0]];
    readTint('BG').forEach(([behind, tint]) => {
        device.fillPath(area(0, height), false, Matrix.identity, behind, tint, 1);
    });
    device.clipPath(area(0, height), false, Matrix.identity);
    options.slice(start, start + visible).forEach(({ value, label }, row) => {
        const rowTop = row * em * LEADING;
        const text = own(new Text());
        text.showString(own(new Font('Helvetica')), [em, 0, 0, -em, em / 4, rowTop + em], label);
        [value]
            .filter((option) => selected.has(option))
            .forEach(() => {
                device.fillPath(area(rowTop, rowTop + em * LEADING), false, Matrix.identity, spaces.DeviceRGB, SELECTED, 1);
            });
        device.fillText(text, Matrix.identity, space, ink, 1);
    });
    device.popClip();
    readTint('BC').forEach(([edge, tint]) => {
        device.strokePath(area(0, height), own(new StrokeState({ lineCap: 'Butt', lineJoin: 'Miter', lineWidth: 1, miterLimit: 10 })), Matrix.identity, edge, tint, 1);
    });
    device.close();
    object.put('TI', start);
    widget.setAppearanceFromDisplayList(null, null, Matrix.identity, list);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FormField };
