import type { CheckboxOptions, DropdownOptions, ListboxOptions, RadioGroupOptions, SignatureFieldOptions, TextFieldOptions } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Cause, Data, Effect, Number, Option, Record, Schema, SchemaIssue, Struct } from 'effect';
import type { PDFDocument, PDFObject, PDFWidget } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Placed<Options, Placement = Widget> = Options & { readonly name: string; readonly widgets: Array.NonEmptyReadonlyArray<Placement> };

type FieldSpec = Data.TaggedEnum<{
    Text: Placed<TextFieldOptions>;
    Checkbox: Placed<CheckboxOptions>;
    Radio: Placed<Omit<RadioGroupOptions, 'options'>, Widget & { readonly option: string }>;
    ComboBox: Placed<DropdownOptions>;
    ListBox: Placed<ListboxOptions>;
    Signature: SignatureFieldOptions & { readonly name: string };
}>;

// --- [MODELS] --------------------------------------------------------------------------

class Widget extends Schema.Opaque<Widget>()(Schema.Struct({ page: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), bounds: Box })) {}

const Item = Schema.Struct({ value: Schema.String, label: Schema.String });

const Common = { name: Schema.String, label: Schema.String, widgets: Schema.NonEmptyArray(Widget), readOnly: Schema.Boolean, required: Schema.Boolean };

const Field = Schema.TaggedUnion({
    Text: { ...Common, value: Schema.String, maxLength: Schema.Option(Schema.Int.check(Schema.isGreaterThan(0))), multiline: Schema.Boolean, comb: Schema.Boolean, password: Schema.Boolean },
    Checkbox: { ...Common, checked: Schema.Boolean },
    Radio: { ...Common, options: Schema.Array(Schema.String), selected: Schema.Option(Schema.String) },
    ComboBox: { ...Common, options: Schema.Array(Item), selected: Schema.Option(Schema.String), editable: Schema.Boolean },
    ListBox: { ...Common, options: Schema.Array(Item), selected: Schema.Array(Schema.String), multiple: Schema.Boolean },
    Signature: { ...Common, signed: Schema.Boolean },
    Button: Common,
});

const FieldSpec = Data.taggedEnum<FieldSpec>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const libpdf = Effect.tryPromise({ try: () => import('@libpdf/core'), catch: PdfError.of({ _tag: 'Unavailable' }, '@libpdf/core') });

const absent = (name: string) => new Cause.NoSuchElementError(`field ${name} absent from the form`);

const states = (widget: PDFWidget): readonly string[] => {
    const found: string[] = [];
    widget
        .getObject()
        .get('AP', 'N')
        .forEach((_, state) => {
            found.push(`${state}`);
        });
    return found.filter((state) => state !== 'Off');
};

const values = (widget: PDFWidget): readonly string[] => {
    const value = widget.getObject().getInheritable('V');
    return value.isString()
        ? [value.asString()]
        : Array.allocate(value.length)
              .keys()
              .map((index) => value.get(index).asString())
              .toArray();
};

const choices = (widget: PDFWidget) => Array.zipWith(widget.getOptions(true), widget.getOptions(false), (value, label) => ({ value, label }));

const terminal = (widget: PDFWidget): PDFObject => {
    const object = widget.getObject();
    return object.get('T').isNull() && !object.get('Parent').isNull() ? object.get('Parent') : object;
};

const KINDS = {
    text: { tag: 'Text', read: (lead) => ({ value: lead.getValue(), maxLength: Option.liftPredicate(lead.getMaxLen(), Number.isGreaterThan(0)) }) },
    checkbox: { tag: 'Checkbox', read: (lead, widgets) => ({ checked: widgets.flatMap(states).includes(lead.getValue()) }) },
    radiobutton: {
        tag: 'Radio',
        read: (lead, widgets) => {
            const options = Array.dedupe(widgets.flatMap(states));
            return { options, selected: Option.liftPredicate(lead.getValue(), (value) => options.includes(value)) };
        },
    },
    combobox: { tag: 'ComboBox', read: (lead) => ({ options: choices(lead), selected: Array.head(values(lead)) }) },
    listbox: { tag: 'ListBox', read: (lead) => ({ options: choices(lead), selected: values(lead) }) },
    signature: { tag: 'Signature', read: (lead) => ({ signed: lead.getObject().getInheritable('V').isDictionary() }) },
    button: { tag: 'Button', read: () => ({}) },
} as const satisfies Record<string, { readonly tag: (typeof Field.Type)['_tag']; read(lead: PDFWidget, widgets: Array.NonEmptyReadonlyArray<PDFWidget>): object }>;

const Kind = Schema.Literals(Struct.keys(KINDS));

const collect = Effect.fnUntraced(function* (document: PDFDocument) {
    const { PDFWidget: flag } = yield* Document.mupdf;
    const pages = yield* Effect.forEach(Document.indices(document), (page) => Effect.map(Document.page(document, page), (loaded) => ({ page, loaded }))).pipe(Effect.catchTag('NoSuchElementError', Effect.die));
    const read = yield* Effect.try({
        try: () =>
            Map.groupBy(
                pages.flatMap(({ page, loaded }) => loaded.getWidgets().map((widget) => ({ page, widget }))),
                ({ widget }) => widget.getName(),
            )
                .values()
                .toArray()
                .filter(Array.isArrayNonEmpty)
                .flatMap((group) => {
                    const lead = Array.headNonEmpty(group).widget;
                    const widgets = Array.map(group, ({ widget }) => widget);
                    return Schema.decodeUnknownOption(Kind)(lead.getFieldType()).pipe(
                        Option.map((kind) => ({
                            widgets,
                            facts: {
                                _tag: KINDS[kind].tag,
                                name: lead.getName(),
                                label: lead.getLabel(),
                                widgets: group.map(({ page, widget }) => {
                                    const [minX, minY, maxX, maxY] = widget.getBounds();
                                    return { page, bounds: Box.fromBounds({ minX, minY, maxX, maxY }) };
                                }),
                                ...Record.map(
                                    {
                                        readOnly: flag.FIELD_IS_READ_ONLY,
                                        required: flag.FIELD_IS_REQUIRED,
                                        multiline: flag.TX_FIELD_IS_MULTILINE,
                                        password: flag.TX_FIELD_IS_PASSWORD,
                                        comb: flag.TX_FIELD_IS_COMB,
                                        editable: flag.CH_FIELD_IS_EDIT,
                                        multiple: flag.CH_FIELD_IS_MULTI_SELECT,
                                    },
                                    (bit) => (lead.getFieldFlags() & bit) !== 0,
                                ),
                                ...KINDS[kind].read(lead, widgets),
                            },
                        })),
                        Option.toArray,
                    );
                }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, 'form fields'),
    });
    return yield* Effect.forEach(read, ({ widgets, facts }) =>
        Schema.decodeUnknownEffect(Field)(facts).pipe(
            Effect.mapBoth({
                onSuccess: (field) => ({ field, widgets }),
                onFailure: PdfError.of({ _tag: 'Malformed' }, `field ${facts.name}`),
            }),
        ),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Forms = {
    Widget,
    Item,
    Field,
    FieldSpec,
    fields: (document: PDFDocument): Effect.Effect<readonly (typeof Field.Type)[], PdfError> => collect(document).pipe(Effect.map(Array.map(({ field }) => field)), Effect.scoped),
    fill: Effect.fn('Forms.fill')(function* (document: PDFDocument, entries: Readonly<Record<string, string | boolean | readonly string[]>>) {
        const held = yield* collect(document);
        const writes = yield* Effect.forEach(Record.toEntries(entries), ([name, value]) =>
            Effect.fromOption(Array.findFirst(held, ({ field }) => field.name === name)).pipe(
                Effect.mapError(() => absent(name)),
                Effect.flatMap(({ field, widgets }): Effect.Effect<Effect.Effect<void, PdfError | Cause.NoSuchElementError>, Schema.SchemaError> => {
                    const lead = Array.headNonEmpty(widgets);
                    const refused = PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, `field ${name}`);
                    const decode = <A>(schema: Schema.Decoder<A>) => Schema.decodeEffect(schema)(value).pipe(Effect.mapError(({ issue }) => new Schema.SchemaError(new SchemaIssue.Pointer([name], issue))));
                    const engage = (call: () => number) =>
                        Effect.try({ try: call, catch: refused }).pipe(
                            Effect.filterOrFail(Boolean, () => refused()),
                            Effect.asVoid,
                        );
                    return Field.matchOrElse(
                        field,
                        {
                            Text: ({ maxLength }) =>
                                decode(
                                    maxLength.pipe(
                                        Option.match({
                                            onNone: () => Schema.String,
                                            onSome: (length) => Schema.String.check(Schema.isMaxLength(length)),
                                        }),
                                    ),
                                ).pipe(Effect.map((text) => engage(() => lead.setTextValue(text)))),
                            Checkbox: ({ checked }) => decode(Schema.Boolean).pipe(Effect.map((wanted) => engage(() => lead.toggle()).pipe(Effect.when(Effect.succeed(wanted !== checked)), Effect.asVoid))),
                            Radio: ({ options, selected }) =>
                                decode(Schema.Literals(options)).pipe(
                                    Effect.map((option) =>
                                        Effect.fromOption(Array.findFirst(widgets, (widget) => states(widget).includes(option))).pipe(
                                            Effect.flatMap((widget) => engage(() => widget.toggle()).pipe(Effect.when(Effect.succeed(!Option.contains(selected, option))))),
                                            Effect.asVoid,
                                        ),
                                    ),
                                ),
                            ComboBox: ({ options, editable }) => decode(editable ? Schema.String : Schema.Literals(options.map(({ value: item }) => item))).pipe(Effect.map((choice) => engage(() => lead.setChoiceValue(choice)))),
                            ListBox: ({ options, multiple }) => {
                                const item = Schema.Literals(options.map(({ value: option }) => option));
                                return multiple
                                    ? decode(Schema.Union([item, Schema.Array(item)])).pipe(
                                          Effect.map((chosen) =>
                                              Effect.try({
                                                  try: () => {
                                                      const selected = Array.dedupe(Array.ensure(chosen));
                                                      terminal(lead).put(
                                                          'V',
                                                          selected.map((option) => document.newString(option)),
                                                      );
                                                      terminal(lead).put(
                                                          'I',
                                                          options.flatMap(({ value: option }, index) => (selected.includes(option) ? [index] : [])),
                                                      );
                                                  },
                                                  catch: refused,
                                              }),
                                          ),
                                      )
                                    : decode(item).pipe(Effect.map((choice) => engage(() => lead.setChoiceValue(choice))));
                            },
                        },
                        () => decode(Schema.Never).pipe(Effect.as(Effect.void)),
                    );
                }),
            ),
        );
        yield* Effect.all(writes, { discard: true });
    }, Effect.scoped),
    reset: Effect.fn('Forms.reset')(function* (document: PDFDocument, names?: readonly string[]) {
        const held = yield* collect(document);
        const chosen = yield* Option.match(Option.fromUndefinedOr(names), {
            onNone: () => Effect.succeed(held),
            onSome: (wanted) =>
                Effect.forEach(wanted, (name) =>
                    Effect.fromOption(
                        Option.liftPredicate(
                            held.filter(({ field }) => field.name === name || field.name.startsWith(`${name}.`)),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                    ).pipe(Effect.mapError(() => absent(name))),
                ).pipe(Effect.map(Array.flatten)),
        });
        yield* Effect.try({
            try: () => {
                const selection = document.newArray();
                chosen.forEach(({ widgets }) => {
                    selection.push(terminal(Array.headNonEmpty(widgets)));
                });
                document.resetForm(selection, false);
            },
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, 'form reset'),
        });
    }, Effect.scoped),
    flatten: (document: PDFDocument): Effect.Effect<void, PdfError> => Effect.try({ try: () => document.bake(false, true), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, 'form flatten') }),
    create: Effect.fn('Forms.create')(function* (bytes: Uint8Array, specs: Array.NonEmptyReadonlyArray<FieldSpec>) {
        const mupdf = yield* Document.mupdf;
        const source = yield* Document.open(bytes);
        const { PDF } = yield* libpdf;
        const target = yield* Effect.tryPromise({ try: () => PDF.load(bytes), catch: PdfError.of({ _tag: 'Malformed' }, 'document') });
        const form = yield* Effect.try({ try: () => target.getOrCreateForm(), catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, 'form') });
        const { isAppendOnly } = form.properties;
        yield* Effect.forEach(
            specs,
            (spec) =>
                Effect.try({
                    try: () =>
                        FieldSpec.$match(spec, {
                            Text: ({ _tag, name, widgets, ...options }) => ({ field: form.createTextField(name, options), widgets }),
                            Checkbox: ({ _tag, name, widgets, ...options }) => ({ field: form.createCheckbox(name, options), widgets }),
                            Radio: ({ _tag, name, widgets, ...options }) => ({ field: form.createRadioGroup(name, { ...options, options: Array.dedupe(widgets.map(({ option }) => option)) }), widgets }),
                            ComboBox: ({ _tag, name, widgets, ...options }) => ({ field: form.createDropdown(name, options), widgets }),
                            ListBox: ({ _tag, name, widgets, ...options }) => ({ field: form.createListbox(name, options), widgets }),
                            Signature: ({ _tag, name, ...options }) => ({ field: form.createSignatureField(name, options), widgets: [] }),
                        }),
                    catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, `field ${spec.name}`),
                }).pipe(
                    Effect.flatMap(({ field, widgets }) =>
                        Effect.forEach(
                            widgets,
                            Effect.fnUntraced(function* ({ page, bounds, ...placement }: Widget & { readonly option?: string }) {
                                const loaded = yield* Document.page(source, page);
                                const drawn = yield* Effect.fromNullishOr(target.getPage(page));
                                yield* Effect.try({
                                    try: () => {
                                        const [minX, minY, maxX, maxY] = mupdf.Rect.transform([bounds.minX, bounds.minY, bounds.maxX, bounds.maxY], mupdf.Matrix.invert(loaded.getTransform()));
                                        drawn.drawField(field, { ...placement, x: minX, y: minY, width: maxX - minX, height: maxY - minY });
                                    },
                                    catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, `field ${spec.name} widget on page ${page + 1}`),
                                });
                            }),
                            { discard: true },
                        ),
                    ),
                ),
            { discard: true },
        );
        return yield* Effect.tryPromise({ try: () => target.save({ incremental: isAppendOnly }), catch: PdfError.of({ _tag: 'Engine', engine: 'libpdf' }, 'document write') });
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Forms };
