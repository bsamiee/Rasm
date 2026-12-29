import { Array, Effect, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import type { PDFAnnotationType, PDFDocument, PDFObject } from 'mupdf';
import { OptionalContent } from '#/content/optional-content';
import type { PdfDocument } from '#/document';
import { PdfObject } from '#/object';

// --- [TYPES] ---------------------------------------------------------------------------

interface Entry {
    readonly holder: () => PDFObject;
    readonly key: string | number;
    readonly ordinal: number;
    readonly site: string;
    readonly name: string;
    readonly value: PDFObject;
    readonly id: string;
    readonly dictionary: boolean;
    readonly annotation: Option.Option<{ readonly subtype: string; readonly owner: string }>;
}

type Rule = (entry: Entry) => Option.Option<readonly string[]>;

type Items = (entry: Entry) => readonly string[];

const has = (object: PDFObject, key: string): boolean => !object.get(key).isNull();

const identify = (value: PDFObject, id: string, key: string | number): string => (value.isIndirect() ? `${value.asIndirect()}` : `${id}/${key}`);

const isAction = Schema.is(Schema.Literals(['JavaScript', 'Launch', 'SubmitForm', 'ImportData']));
const isActionKey = Schema.is(Schema.Literals(['A', 'Next', 'OpenAction']));

const itself: Items = ({ id }) => [id];

const nothing: Items = () => [];

const byKey =
    (table: Readonly<Record<string, Items>>): Rule =>
    (entry) =>
        Predicate.isString(entry.key) ? Option.map(Record.get(table, entry.key), (items) => items(entry)) : Option.none();

const byAnnotation = (subtypes: Array.NonEmptyReadonlyArray<PDFAnnotationType>): Rule => {
    const members: ReadonlySet<string> = new Set(subtypes);
    return ({ annotation }) => Option.flatMap(annotation, ({ subtype, owner }) => (members.has(subtype) ? Option.some([owner]) : Option.none()));
};

const byDictionary =
    (predicate: (value: PDFObject) => boolean): Rule =>
    ({ value, id, dictionary }) =>
        dictionary && predicate(value) ? Option.some([id]) : Option.none();

const anyOf =
    (rules: Array.NonEmptyReadonlyArray<Rule>): Rule =>
    (entry) =>
        Array.findFirst(rules, (rule) => rule(entry));

const CATEGORIES = {
    Metadata: byKey({ Info: itself, Metadata: itself }),
    Attachments: anyOf([byKey({ EmbeddedFiles: nothing, AF: nothing }), byAnnotation(['FileAttachment']), byDictionary((value) => has(value, 'EF'))]),
    Scripts: anyOf([
        byKey({ JavaScript: nothing, AA: ({ value, id }) => PdfObject.pairs(value).map(([key, action]) => identify(action, id, key)) }),
        ({ name, value, id, dictionary }) => (dictionary && (has(value, 'JS') || (isActionKey(name) && Option.exists(PdfObject.name(value.get('S')), isAction))) ? Option.some([id]) : Option.none()),
    ]),
    Comments: byAnnotation(['Text', 'FreeText', 'Line', 'Square', 'Circle', 'Polygon', 'PolyLine', 'Highlight', 'Underline', 'Squiggly', 'StrikeOut', 'Caret', 'Stamp', 'Ink', 'Sound', 'Redact', 'Projection', 'Popup']),
    FormFields: anyOf([
        byKey({ AcroForm: nothing }),
        byAnnotation(['Widget']),
        ({ value, id, dictionary }) => (dictionary && (has(value, 'FT') || (has(value, 'T') && (has(value, 'Kids') || has(value, 'Parent')))) ? Option.some(PdfObject.pairs(value.get('Kids')).some(([, kid]) => has(kid, 'T')) ? [] : [id]) : Option.none()),
    ]),
    Bookmarks: anyOf([byKey({ Outlines: nothing }), byDictionary((value) => has(value, 'Title') && has(value, 'Parent'))]),
    Links: byAnnotation(['Link']),
    Thumbnails: byKey({ Thumb: itself }),
    PrivateData: byKey({ PieceInfo: itself }),
} satisfies Record<string, Rule>;

const Category = Schema.Literals(Struct.keys(CATEGORIES));

class HiddenInformation extends Schema.Class<HiddenInformation, { readonly brand: unique symbol }>('HiddenInformation')({ counts: Schema.ReadonlyMap(Category, Schema.Int), hiddenGroupCount: Schema.Int, earlierRevisions: Schema.Int }) {
    static readonly Category = Category;

    static readonly find = Effect.fn('HiddenInformation.find')(function* (document: PdfDocument) {
        const { findings, earlierRevisions } = yield* document.use('hidden information', (pdf) => ({ findings: scan(pdf), earlierRevisions: pdf.countVersions() - 1 }));
        const { groups } = yield* OptionalContent.read(document);
        const grouped = Map.groupBy(findings, Struct.get('category'));
        const counts = new Map(
            Category.literals.flatMap((category) => {
                const items = new Set(grouped.get(category)?.flatMap(Struct.get('items')));
                return items.size === 0 ? [] : [[category, items.size] as const];
            }),
        );
        return HiddenInformation.make({ counts, hiddenGroupCount: groups.filter(({ visible }) => !visible).length, earlierRevisions });
    });

    static readonly remove = Effect.fn('HiddenInformation.remove')(function* (document: PdfDocument, categories: ReadonlySet<typeof Category.Type>, options: Omit<NonNullable<Parameters<PdfDocument['save']>[0]>, 'clean' | 'sanitize'> = {}) {
        yield* document.use('hidden information', (pdf) => {
            const cuts = new Map(scan(pdf, [...categories]).map(({ entry }) => [entry.site, entry] as const));
            Array.sort(cuts.values(), DELETION).forEach(({ holder, key }) => holder().delete(key));
        });
        return yield* document.save({ garbage: 'compact', ...options, clean: true, sanitize: true });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const DELETION = Order.mapInput(Order.flip(Order.Number), ({ ordinal }: Entry) => ordinal);

const annotationOf = (value: PDFObject, id: string): Entry['annotation'] => {
    const child = (object: PDFObject, parent: string, key: string) => {
        const item = object.get(key);
        return { object: item, id: identify(item, parent, key) };
    };
    const target = Option.contains(PdfObject.name(value.get('Type')), 'OBJR') ? child(value, id, 'Obj') : { object: value, id };
    const parent = child(target.object, target.id, 'Parent');
    const base = !parent.object.isNull() && has(parent.object, 'Subtype') ? parent : target;
    return Option.map(PdfObject.name(base.object.get('Subtype')), (subtype) => {
        const keys = has(base.object, 'T') ? ['FS'] : ['FS', 'Parent'];
        const owner = keys.find((key) => has(base.object, key));
        return { subtype, owner: owner === undefined ? base.id : child(base.object, base.id, owner).id };
    });
};

const readEntries = (holder: () => PDFObject, parent: string, name: string): readonly Entry[] =>
    PdfObject.pairs(holder()).flatMap(([key, value], ordinal) => {
        const id = identify(value, parent, key);
        const dictionary = value.isDictionary();
        const entry: Entry = { holder, key, ordinal, site: `${parent}/${key}`, name: Predicate.isString(key) ? key : name, value, id, dictionary, annotation: dictionary ? annotationOf(value, id) : Option.none() };
        return !value.isIndirect() && (dictionary || value.isArray()) ? [entry, ...readEntries(() => value, id, entry.name)] : [entry];
    });

const scan = (document: PDFDocument, categories: readonly (typeof Category.Type)[] = Category.literals) => {
    const objects = Array.allocate(document.countObjects()).keys().drop(1);
    const trailer = readEntries(() => document.getTrailer(), 'trailer', 'trailer');
    const entries = [...trailer, ...objects.flatMap((number) => readEntries(() => document.newIndirect(number), `${number}`, ''))];
    return entries.flatMap((entry) => categories.flatMap((category) => Option.toArray(CATEGORIES[category](entry)).map((items) => ({ entry, category, items }))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HiddenInformation };
