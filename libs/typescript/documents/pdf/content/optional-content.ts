import { Array, Cause, Effect, HashSet, Match, Number, Option, Record, Schema } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = typeof Label.Type | typeof Member.Type | Nested;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const;
const STATES = { ON: true, OFF: false } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Configuration extends Schema.Opaque<Configuration>()(Schema.Struct({ name: Schema.Option(Schema.String), creator: Schema.Option(Schema.String) })) {}

class Group extends Schema.Opaque<Group>()(Schema.Struct({ index: Schema.Int, name: Schema.String, visible: Schema.Boolean })) {}

class Definition extends Schema.Opaque<Definition>()(Schema.Struct({ name: Schema.String, intent: Schema.optionalKey(Schema.Literals(['View', 'Design'])), visible: Schema.Boolean })) {}

const Label = Schema.TaggedStruct('Label', { text: Schema.String });
const Member = Schema.TaggedStruct('Group', { index: Schema.Int, locked: Schema.Boolean, radio: Schema.Option(Schema.Int) });
class Nested extends Schema.Opaque<Nested>()(Schema.TaggedStruct('Nested', { label: Schema.Option(Schema.String), entries: Schema.Array(Schema.suspend((): Schema.Codec<Entry> => Entry)) })) {}
const Entry = Schema.Union([Label, Member, Nested]).pipe(Schema.toTaggedUnion('_tag'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (document: PDFDocument, ...path: readonly string[]): PDFObject => document.getTrailer().get('Root', 'OCProperties', ...path);

const numbers = (array: PDFObject): readonly number[] => PdfObject.elements(array).map((item) => item.asIndirect());

const choices = (document: PDFDocument): readonly { readonly number: number; readonly dictionary: PDFObject }[] => [
    ...[read(document, 'D')].filter((dictionary) => dictionary.isDictionary()).map((dictionary) => ({ number: -1, dictionary })),
    ...PdfObject.elements(read(document, 'Configs')).map((dictionary, number) => ({ number, dictionary })),
];

const pick = <A>(items: readonly A[], index: number, kind: string): Effect.Effect<A, Cause.NoSuchElementError> =>
    Effect.fromOption(Array.get(items, index).pipe(Option.filter(() => Number.Number.isInteger(index))), () => new Cause.NoSuchElementError(items.length === 0 ? `${kind} ${index} absent` : `${kind} ${index} outside 0..${items.length - 1}`));

const layer = (document: PDFDocument, groups: readonly PDFObject[], group: PDFObject): Option.Option<number> => {
    const loaded = document.countLayers();
    return Option.liftPredicate(groups.filter((other) => other.asIndirect() > group.asIndirect()).length - (groups.length - loaded), (index) => Number.between(index, { minimum: 0, maximum: loaded - 1 }) && document.getLayerName(index) === group.get('Name').asString());
};

const place = (defaults: PDFObject, group: PDFObject, visible: boolean): void => {
    Array.forEach(Record.toEntries(STATES), ([key, state]) => {
        defaults.put(key, [...PdfObject.elements(defaults.get(key)).filter((other) => other.asIndirect() !== group.asIndirect()), ...(state === visible ? [group] : [])]);
    });
};

const entries = (items: readonly PDFObject[], scope: { readonly groups: readonly number[]; readonly locked: readonly number[]; readonly radios: readonly (readonly number[])[]; readonly seen: HashSet.HashSet<number> }): readonly Entry[] =>
    items.flatMap((item): readonly Entry[] =>
        Match.value(item).pipe(
            Match.when(
                (candidate: PDFObject) => candidate.isString(),
                (label) => [Label.make({ text: label.asString() })],
            ),
            Match.when(
                (candidate: PDFObject) => candidate.isArray() && !HashSet.has(scope.seen, candidate.asIndirect()),
                (array) => {
                    const members = PdfObject.elements(array);
                    const label = Option.flatMap(Array.head(members), PdfObject.text);
                    return [Nested.make({ label, entries: entries(Option.isSome(label) ? members.slice(1) : members, { ...scope, seen: array.isIndirect() ? HashSet.add(scope.seen, array.asIndirect()) : scope.seen }) })];
                },
            ),
            Match.orElse((group) =>
                Array.findFirstIndex(scope.groups, (number) => number === group.asIndirect()).pipe(
                    Option.map((index) => Member.make({ index, locked: scope.locked.includes(group.asIndirect()), radio: Array.findFirstIndex(scope.radios, (radio) => radio.includes(group.asIndirect())) })),
                    Option.toArray,
                ),
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const OptionalContent = {
    Configuration,
    Group,
    Definition,
    Entry,
    configurations: Effect.fn('OptionalContent.configurations')(function* (document: PDFDocument) {
        return yield* Effect.try({
            try: () => choices(document).map(({ dictionary }) => Configuration.make({ name: PdfObject.text(dictionary.get('Name')), creator: PdfObject.text(dictionary.get('Creator')) })),
            catch: PdfError.from(ENGINE, 'optional content configurations'),
        });
    }),
    select: Effect.fn('OptionalContent.select')(function* (document: PDFDocument, configuration: number) {
        const subject = `optional content configuration ${configuration}`;
        const { number } = yield* pick(yield* Effect.try({ try: () => choices(document), catch: PdfError.from(ENGINE, subject) }), configuration, 'optional content configuration');
        yield* Effect.try({ try: () => document.selectLayerConfig(number), catch: PdfError.from(ENGINE, subject) });
    }),
    groups: Effect.fn('OptionalContent.groups')(function* (document: PDFDocument) {
        return yield* Effect.try({
            try: () => {
                const groups = PdfObject.elements(read(document, 'OCGs'));
                return groups.map((group, index) =>
                    Group.make({
                        index,
                        name: group.get('Name').asString(),
                        visible: Option.match(layer(document, groups, group), { onNone: () => true, onSome: (loaded) => document.isLayerVisible(loaded) }),
                    }),
                );
            },
            catch: PdfError.from(ENGINE, 'optional content groups'),
        });
    }),
    panel: Effect.fn('OptionalContent.panel')(function* (document: PDFDocument, configuration: number = 0) {
        const subject = `optional content configuration ${configuration} panel`;
        const { dictionary } = yield* pick(yield* Effect.try({ try: () => choices(document), catch: PdfError.from(ENGINE, subject) }), configuration, 'optional content configuration');
        return yield* Effect.try({
            try: () => {
                const inherited = (key: string) => Option.getOrElse(PdfObject.present(dictionary.get(key)), () => read(document, 'D', key));
                return entries(PdfObject.elements(inherited('Order')), { groups: numbers(read(document, 'OCGs')), locked: numbers(dictionary.get('Locked')), radios: PdfObject.elements(inherited('RBGroups')).map(numbers), seen: HashSet.empty() });
            },
            catch: PdfError.from(ENGINE, subject),
        });
    }),
    setVisible: Effect.fn('OptionalContent.setVisible')(function* (document: PDFDocument, group: number, visible: boolean) {
        const subject = `optional content group ${group}`;
        const groups = yield* Effect.try({ try: () => PdfObject.elements(read(document, 'OCGs')), catch: PdfError.from(ENGINE, subject) });
        const target = yield* pick(groups, group, 'optional content group');
        const loaded = yield* Effect.try({ try: () => layer(document, groups, target), catch: PdfError.from(ENGINE, subject) }).pipe(Effect.flatMap((found) => Effect.fromOption(found, () => PdfError.of({ _tag: 'Unsupported', engine: 'mupdf' }, `${subject} render state`))));
        yield* Effect.try({
            try: () => {
                document.setLayerVisible(loaded, visible);
                place(
                    PdfObject.ensure(read(document), 'D', () => document.newDictionary()),
                    target,
                    visible,
                );
            },
            catch: PdfError.from(ENGINE, subject),
        });
    }),
    create: Effect.fn('OptionalContent.create')(function* (document: PDFDocument, { name, intent, visible }: Definition) {
        return yield* Effect.try({
            try: () => {
                const properties = PdfObject.ensure(document.getTrailer().get('Root'), 'OCProperties', () => document.newDictionary());
                const group = document.addObject({ Type: 'OCG', ...(intent === undefined ? {} : { Intent: intent }) });
                group.put('Name', document.newString(name));
                const defaults = PdfObject.ensure(properties, 'D', () => document.newDictionary());
                PdfObject.ensure(properties, 'OCGs', () => document.newArray()).push(group);
                place(defaults, group, visible);
                PdfObject.ensure(defaults, 'Order', () => document.newArray()).push(group);
                return group;
            },
            catch: PdfError.from(ENGINE, `optional content group ${name}`),
        });
    }),
    flatten: Effect.fn('OptionalContent.flatten')(function* (document: PDFDocument) {
        return yield* Effect.try({
            try: () => {
                const groups = read(document, 'OCGs').length;
                document.getTrailer().get('Root').delete('OCProperties');
                Array.allocate(document.countLayers())
                    .keys()
                    .forEach((loaded) => document.setLayerVisible(loaded, true));
                return { groups } as const;
            },
            catch: PdfError.from(ENGINE, 'optional content'),
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { OptionalContent };
