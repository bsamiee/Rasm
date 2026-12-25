import { Array, Effect, HashSet, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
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

const has = (object: PDFObject, key: string): boolean => Option.isSome(PdfObject.present(object.get(key)));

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
    const member = Schema.is(Schema.Literals(subtypes));
    return ({ annotation }) =>
        annotation.pipe(
            Option.filter(({ subtype }) => member(subtype)),
            Option.map(({ owner }) => [owner]),
        );
};

const byDictionary =
    (predicate: (value: PDFObject) => boolean): Rule =>
    ({ value, id, dictionary }) =>
        dictionary && predicate(value) ? Option.some([id]) : Option.none();

const anyOf =
    (rules: Array.NonEmptyReadonlyArray<Rule>): Rule =>
    (entry) =>
        Option.firstSomeOf(rules.map((rule) => rule(entry)));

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
        const itemCounts = Category.literals.map((category) => [category, HashSet.size(HashSet.fromIterable(findings.flatMap((finding) => (finding.category === category ? finding.items : []))))] as const);
        return HiddenInformation.make({ counts: new Map(itemCounts.filter(([, count]) => count > 0)), hiddenGroupCount: groups.filter(({ visible }) => !visible).length, earlierRevisions });
    });

    static readonly remove = Effect.fn('HiddenInformation.remove')(function* (document: PdfDocument, categories: ReadonlySet<typeof Category.Type>, options: Omit<NonNullable<Parameters<PdfDocument['save']>[0]>, 'clean' | 'sanitize'> = {}) {
        yield* document.use('hidden information', (pdf) => {
            const cuts = new Map(scan(pdf).flatMap(({ entry, category }) => (categories.has(category) ? [[entry.site, entry] as const] : [])));
            Array.sort(cuts.values(), DELETION).forEach(({ holder, key }) => holder().delete(key));
        });
        return yield* document.save({ garbage: 'compact', ...options, clean: true, sanitize: true });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const DELETION = Order.mapInput(Order.flip(Order.Number), ({ ordinal }: Entry) => ordinal);

const readEntries = (holder: () => PDFObject, id: string, name: string): readonly Entry[] =>
    PdfObject.pairs(holder()).flatMap(([key, value], ordinal) => {
        const here = identify(value, id, key);
        const dictionary = value.isDictionary();
        const entry: Entry = {
            holder,
            key,
            ordinal,
            site: `${id}/${key}`,
            name: Predicate.isString(key) ? key : name,
            value,
            id: here,
            dictionary,
            annotation: Option.liftPredicate(value, (candidate) => candidate.isDictionary()).pipe(
                Option.map((object) => (Option.contains(PdfObject.name(object.get('Type')), 'OBJR') ? { object: object.get('Obj'), id: identify(object.get('Obj'), here, 'Obj') } : { object, id: here })),
                Option.map((target) =>
                    PdfObject.present(target.object.get('Parent')).pipe(
                        Option.filter((parent) => has(parent, 'Subtype')),
                        Option.match({ onNone: () => target, onSome: (parent) => ({ object: parent, id: identify(parent, target.id, 'Parent') }) }),
                    ),
                ),
                Option.flatMap((base) =>
                    Option.map(PdfObject.name(base.object.get('Subtype')), (subtype) => ({
                        subtype,
                        owner: Option.firstSomeOf([Option.map(PdfObject.present(base.object.get('FS')), (file) => identify(file, base.id, 'FS')), has(base.object, 'T') ? Option.none() : Option.map(PdfObject.present(base.object.get('Parent')), (field) => identify(field, base.id, 'Parent'))]).pipe(
                            Option.getOrElse(() => base.id),
                        ),
                    })),
                ),
            ),
        };
        return !value.isIndirect() && (dictionary || value.isArray()) ? [entry, ...readEntries(() => value, here, entry.name)] : [entry];
    });

const scan = (document: PDFDocument) =>
    [
        ...readEntries(() => document.getTrailer(), 'trailer', 'trailer'),
        ...Array.allocate(document.countObjects())
            .keys()
            .drop(1)
            .flatMap((number) => readEntries(() => document.newIndirect(number), `${number}`, '')),
    ].flatMap((entry) =>
        Category.literals.flatMap((category) =>
            CATEGORIES[category](entry).pipe(
                Option.map((items) => ({ entry, category, items })),
                Option.toArray,
            ),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { HiddenInformation };
