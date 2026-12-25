import { Array, Effect, HashSet, Number, Option, Order, Predicate, Schema, Struct } from 'effect';
import type { Data } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import { PdfObject } from '#/engines/object';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.Option(Schema.String);

const Group = Schema.Struct({ object: Schema.Int, name: Schema.String, intents: Schema.Array(Schema.String), visible: Schema.Boolean, locked: Schema.Boolean, radio: Schema.Option(Schema.Int) });

type OptionalContentEntry = Data.TaggedEnum<{ Label: { readonly text: string }; Group: { readonly group: typeof Group.Type }; Order: { readonly label: Option.Option<string>; readonly entries: readonly OptionalContentEntry[] } }>;

const Entry = Schema.TaggedUnion({ Label: { text: Schema.String }, Group: { group: Group }, Order: { label: Text, entries: Schema.Array(Schema.suspend((): Schema.Codec<OptionalContentEntry, unknown> => Entry)) } });

class OptionalContent extends Schema.Class<OptionalContent, { readonly brand: unique symbol }>('OptionalContent')({ groups: Schema.Array(Group), configurations: Schema.Array(Schema.Struct({ name: Text, creator: Text, order: Schema.Array(Entry) })) }) {
    static readonly Group = Group;
    static readonly Entry = Entry;

    static readonly read = Effect.fn('OptionalContent.read')((document: PdfDocument) =>
        document.use('optional content', (pdf) => {
            const groups = PdfObject.elements(properties(pdf, 'OCGs'));
            const [defaults, ...alternates] = configurations(pdf);
            return OptionalContent.make({
                groups: groups.map(described(pdf, groups, defaults)),
                configurations: Array.fromNullishOr(defaults)
                    .concat(alternates)
                    .map((configuration) => {
                        const held = groups.map(described(pdf, groups, configuration));
                        return { name: PdfObject.text(configuration.get('Name')), creator: PdfObject.text(configuration.get('Creator')), order: entries(new Map(held.map((group) => [group.object, group])), inherited(pdf, configuration, 'Order'), HashSet.empty()) };
                    }),
            });
        }),
    );

    static readonly create = Effect.fn('OptionalContent.create')((document: PdfDocument, { name, intents = ['View'], visible = true }: Pick<typeof Group.Type, 'name'> & Partial<Pick<typeof Group.Type, 'intents' | 'visible'>>) =>
        document
            .use(`optional content group ${name}`, (pdf) => {
                const held = PdfObject.ensure(pdf.getTrailer().get('Root'), 'OCProperties', () => pdf.newDictionary());
                const defaults = PdfObject.ensure(held, 'D', () => pdf.newDictionary());
                const group = pdf.addObject({ Type: 'OCG', Name: pdf.newString(name), Intent: intents.map((intent) => pdf.newName(intent)) });
                [PdfObject.ensure(held, 'OCGs', () => pdf.newArray()), PdfObject.ensure(defaults, 'Order', () => pdf.newArray())].forEach((list) => {
                    list.push(group);
                });
                return { object: group.asIndirect() };
            })
            .pipe(Effect.flatMap((group) => OptionalContent.show(document, group, visible))),
    );

    static readonly show = Effect.fn('OptionalContent.show')(function* (document: PdfDocument, { object }: Pick<typeof Group.Type, 'object'>, visible: boolean) {
        const subject = `optional content group ${object}`;
        const placed = yield* document.use(subject, (pdf) => {
            const groups = PdfObject.elements(properties(pdf, 'OCGs'));
            return Option.map(
                Array.findFirst(groups, (group) => group.asIndirect() === object),
                (group) => {
                    const defaults = PdfObject.dictionary(properties(pdf), 'D');
                    place(defaults, group, visible);
                    Array.fromNullishOr(layers(pdf, groups).get(object)).forEach((loaded) => pdf.setLayerVisible(loaded, visible));
                    return described(pdf, groups, defaults)(group);
                },
            );
        });
        const group = yield* Effect.fromOption(placed, () => PdfError.of({ _tag: 'Missing' }, subject));
        return group.visible === visible ? group : yield* Effect.as(document.bytes, { ...group, visible });
    });

    static readonly select = Effect.fn('OptionalContent.select')((document: PdfDocument, configuration: number) =>
        document
            .use(`optional content configuration ${configuration}`, (pdf) => {
                const known = Number.between(configuration, { minimum: 0, maximum: configurations(pdf).length - 1 });
                [configuration - 1].filter(() => known).forEach((alternate) => pdf.selectLayerConfig(alternate));
                return known;
            })
            .pipe(
                Effect.filterOrFail(Predicate.isTruthy, () => PdfError.of({ _tag: 'Missing' }, `optional content configuration ${configuration}`)),
                Effect.asVoid,
            ),
    );

    static readonly flatten = Effect.fn('OptionalContent.flatten')((document: PdfDocument) =>
        document.use('optional content', (pdf) => {
            pdf.getTrailer().get('Root').delete('OCProperties');
            Array.allocate(pdf.countLayers())
                .keys()
                .forEach((loaded) => pdf.setLayerVisible(loaded, true));
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const properties = (pdf: PDFDocument, ...path: readonly string[]): PDFObject => pdf.getTrailer().get('Root', 'OCProperties', ...path);

const configurations = (pdf: PDFDocument): readonly PDFObject[] => [...Option.toArray(PdfObject.present(properties(pdf, 'D'))), ...PdfObject.elements(properties(pdf, 'Configs'))];

const inherited = (pdf: PDFDocument, configuration: PDFObject | undefined, key: 'Order' | 'RBGroups'): PDFObject =>
    Option.fromUndefinedOr(configuration).pipe(
        Option.flatMap((held) => PdfObject.present(held.get(key))),
        Option.getOrElse(() => properties(pdf, 'D', key)),
    );

const layers = (pdf: PDFDocument, groups: readonly PDFObject[]): ReadonlyMap<number, number> => {
    const absent = groups.length - pdf.countLayers();
    const newest = Array.sort(
        groups.map((group) => ({ object: group.asIndirect(), name: group.get('Name').asString() })),
        Order.mapInput(Order.flip(Order.Number), ({ object }: { readonly object: number }) => object),
    );
    return new Map(newest.flatMap(({ object, name }, rank) => (rank >= absent && pdf.getLayerName(rank - absent) === name ? [[object, rank - absent] as const] : [])));
};

const described = (pdf: PDFDocument, groups: readonly PDFObject[], configuration: PDFObject | undefined): ((group: PDFObject) => typeof Group.Type) => {
    const members = (list: PDFObject) => new Set(PdfObject.elements(list).map((held) => held.asIndirect()));
    const loaded = layers(pdf, groups);
    const locked = configuration === undefined ? new Set<number>() : members(configuration.get('Locked'));
    const radios = PdfObject.elements(inherited(pdf, configuration, 'RBGroups')).map(members);
    return (group) => {
        const object = group.asIndirect();
        return Group.make({
            object,
            name: group.get('Name').asString(),
            intents: PdfObject.items(group.get('Intent')).map((intent) => intent.asName()),
            visible: Array.fromNullishOr(loaded.get(object)).every((layer) => pdf.isLayerVisible(layer)),
            locked: locked.has(object),
            radio: Array.findFirstIndex(radios, (radio) => radio.has(object)),
        });
    };
};

const place = (defaults: PDFObject, group: PDFObject, visible: boolean): void =>
    Struct.keys({ ON: true, OFF: false }).forEach((key) => {
        const others = PdfObject.elements(defaults.get(key)).filter((other) => !PdfObject.isSame(other, group));
        defaults.put(key, (key === 'ON') === visible ? [...others, group] : others);
    });

const entries = (groups: ReadonlyMap<number, typeof Group.Type>, order: PDFObject, seen: HashSet.HashSet<number>): readonly OptionalContentEntry[] =>
    PdfObject.elements(order).flatMap((item): readonly OptionalContentEntry[] => {
        const label = PdfObject.text(item);
        const nested = item.isArray() && !HashSet.has(seen, item.asIndirect()) ? [entries(groups, item, item.isIndirect() ? HashSet.add(seen, item.asIndirect()) : seen)] : [];
        return [
            ...Option.toArray(label).map((text) => Entry.cases.Label.make({ text })),
            ...nested.map((held) => {
                const heading = PdfObject.text(item.get(0));
                return Entry.cases.Order.make({ label: heading, entries: Option.isSome(heading) ? held.slice(1) : held });
            }),
            ...Array.fromNullishOr(groups.get(item.asIndirect())).map((group) => Entry.cases.Group.make({ group })),
        ];
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { OptionalContent };
