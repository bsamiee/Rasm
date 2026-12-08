import { Array, Effect, Option, Order, Predicate, Record, Schema, Struct } from 'effect';
import type { PDFAnnotationType, PDFDocument, PDFObject } from 'mupdf';
import { OptionalContent } from '#/content/optional-content';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface Entry {
    readonly holder: () => PDFObject;
    readonly key: string | number;
    readonly ordinal: number;
    readonly site: string;
    readonly name: string;
    readonly value: PDFObject;
    readonly at: string;
    readonly dictionary: boolean;
    readonly annotation: Option.Option<{ readonly subtype: string; readonly owner: string }>;
}

type Rule = (entry: Entry) => Option.Option<readonly string[]>;

type Items = (entry: Entry) => readonly string[];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const;
const REFERENCE = Schema.is(Schema.Literal('OBJR'));
const ACTIONS = Schema.is(Schema.Literals(['JavaScript', 'Launch', 'SubmitForm', 'ImportData']));
const POSITIONS = Schema.is(Schema.Literals(['A', 'Next']));
const DELETION = Order.mapInput(Order.flip(Order.Number), ({ ordinal }: Entry) => ordinal);

// --- [OPERATIONS] ----------------------------------------------------------------------

const present = (object: PDFObject, key: string): Option.Option<PDFObject> => Option.liftPredicate(object.get(key), (value) => !value.isNull());

const has = (object: PDFObject, key: string): boolean => Option.isSome(present(object, key));

const named = (object: PDFObject, key: string): Option.Option<string> =>
    Option.map(
        Option.liftPredicate(object.get(key), (value) => value.isName()),
        (value) => value.asName(),
    );

const identity = (value: PDFObject, at: string, key: string | number): string => (value.isIndirect() ? `${value.asIndirect()}` : `${at}/${key}`);

const children = (container: PDFObject): readonly (readonly [string | number, PDFObject])[] => {
    const held: (readonly [string | number, PDFObject])[] = [];
    container.forEach((value, key) => {
        held.push([key, value]);
    });
    return held;
};

const located = (holder: () => PDFObject, at: string, name: string): readonly Entry[] =>
    children(holder()).flatMap(([key, value], ordinal) => {
        const here = identity(value, at, key);
        const dictionary = value.isDictionary();
        const entry: Entry = {
            holder,
            key,
            ordinal,
            site: `${at}/${key}`,
            name: Predicate.isString(key) ? key : name,
            value,
            at: here,
            dictionary,
            annotation: Option.liftPredicate(value, () => dictionary).pipe(
                Option.map((object) => (Option.exists(named(object, 'Type'), REFERENCE) ? { object: object.get('Obj'), at: identity(object.get('Obj'), here, 'Obj') } : { object, at: here })),
                Option.map((target) =>
                    present(target.object, 'Parent').pipe(
                        Option.filter((parent) => has(parent, 'Subtype')),
                        Option.match({ onNone: () => target, onSome: (parent) => ({ object: parent, at: identity(parent, target.at, 'Parent') }) }),
                    ),
                ),
                Option.flatMap((base) =>
                    Option.map(named(base.object, 'Subtype'), (subtype) => ({
                        subtype,
                        owner: Option.firstSomeOf([
                            Option.map(present(base.object, 'FS'), (file) => identity(file, base.at, 'FS')),
                            present(base.object, 'Parent').pipe(
                                Option.filter(() => !has(base.object, 'T')),
                                Option.map((field) => identity(field, base.at, 'Parent')),
                            ),
                        ]).pipe(Option.getOrElse(() => base.at)),
                    })),
                ),
            ),
        };
        return value.isIndirect() || !(dictionary || value.isArray()) ? [entry] : [entry, ...located(() => value, here, entry.name)];
    });

const own: Items = ({ at }) => [at];

const nested: Items = () => [];

const keyed =
    (table: Readonly<Record<string, Items>>): Rule =>
    (entry) =>
        Predicate.isString(entry.key) ? Option.map(Record.get(table, entry.key), (items) => items(entry)) : Option.none();

const annotated = (subtypes: Array.NonEmptyReadonlyArray<PDFAnnotationType>): Rule => {
    const member = Schema.is(Schema.Literals(subtypes));
    return ({ annotation }) =>
        annotation.pipe(
            Option.filter(({ subtype }) => member(subtype)),
            Option.map(({ owner }) => [owner]),
        );
};

const valued =
    (predicate: (value: PDFObject) => boolean): Rule =>
    ({ value, at, dictionary }) =>
        dictionary && predicate(value) ? Option.some([at]) : Option.none();

const either =
    (rules: Array.NonEmptyReadonlyArray<Rule>): Rule =>
    (entry) =>
        Option.firstSomeOf(rules.map((rule) => rule(entry)));

// --- [CATEGORIES] ----------------------------------------------------------------------

const CATEGORIES = {
    Metadata: keyed({ Info: own, Metadata: own }),
    Attachments: either([keyed({ EmbeddedFiles: nested, AF: nested }), annotated(['FileAttachment']), valued((value) => has(value, 'EF'))]),
    Scripts: either([
        keyed({ JavaScript: nested, OpenAction: own, AA: ({ value, at }) => children(value).map(([key, action]) => identity(action, at, key)) }),
        ({ name, value, at, dictionary }) => (dictionary && (has(value, 'JS') || (POSITIONS(name) && Option.exists(named(value, 'S'), ACTIONS))) ? Option.some([at]) : Option.none()),
    ]),
    Comments: annotated(['Text', 'FreeText', 'Line', 'Square', 'Circle', 'Polygon', 'PolyLine', 'Highlight', 'Underline', 'Squiggly', 'StrikeOut', 'Caret', 'Stamp', 'Ink', 'Sound', 'Redact', 'Projection', 'Popup']),
    FormFields: either([
        keyed({ AcroForm: nested }),
        annotated(['Widget']),
        ({ value, at, dictionary }) => (dictionary && !has(value, 'Subtype') && (has(value, 'FT') || (has(value, 'T') && (has(value, 'Kids') || has(value, 'Parent')))) ? Option.some(children(value.get('Kids')).some(([, kid]) => has(kid, 'T')) ? [] : [at]) : Option.none()),
    ]),
    Bookmarks: either([keyed({ Outlines: nested }), valued((value) => has(value, 'Title') && has(value, 'Parent'))]),
    Links: annotated(['Link']),
    Thumbnails: keyed({ Thumb: own }),
    PrivateData: keyed({ PieceInfo: own }),
} satisfies Record<string, Rule>;

const Category = Schema.Literals(Struct.keys(CATEGORIES));

class Report extends Schema.Opaque<Report>()(Schema.Struct({ found: Schema.ReadonlyMap(Category, Schema.Int), hiddenGroups: Schema.Int, revisions: Schema.Int })) {}

const scan = (document: PDFDocument) =>
    [
        ...located(() => document.getTrailer(), 'trailer', 'trailer'),
        ...Array.allocate(document.countObjects())
            .keys()
            .drop(1)
            .flatMap((number) => located(() => document.newIndirect(number), `${number}`, '')),
    ].flatMap((entry) =>
        Category.literals.flatMap((category) =>
            CATEGORIES[category](entry).pipe(
                Option.map((items) => ({ entry, category, items })),
                Option.toArray,
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const HiddenInformation = {
    Category,
    Report,
    find: Effect.fn('HiddenInformation.find')(function* (document: PDFDocument) {
        const { findings, revisions } = yield* Effect.try({ try: () => ({ findings: scan(document), revisions: document.countVersions() - 1 }), catch: PdfError.of(ENGINE, 'hidden information') });
        const groups = yield* OptionalContent.groups(document);
        return Report.make({
            found: new Map(Category.literals.map((category) => [category, new Set(findings.filter((finding) => finding.category === category).flatMap(({ items }) => items)).size] as const).filter(([, count]) => count > 0)),
            hiddenGroups: groups.filter(({ visible }) => !visible).length,
            revisions,
        });
    }),
    remove: Effect.fn('HiddenInformation.remove')(function* (document: PDFDocument, categories: ReadonlySet<typeof Category.Type>, options: Omit<typeof Document.WriteOptions.cases.Full.Type, '_tag' | 'clean' | 'sanitize'> = {}) {
        yield* Effect.try({
            try: () => {
                const cuts = new Map(scan(document).flatMap(({ entry, category }) => (categories.has(category) ? [[entry.site, entry] as const] : [])));
                Array.sort(cuts.values(), DELETION).forEach(({ holder, key }) => {
                    holder().delete(key);
                });
            },
            catch: PdfError.of(ENGINE, 'hidden information removal'),
        });
        return yield* Document.save(document, Document.WriteOptions.cases.Full.make({ garbage: 'compact', ...options, clean: true, sanitize: true }));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HiddenInformation };
