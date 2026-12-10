import type { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Function, HashSet, Option, Record, Schema, Struct } from 'effect';
import type { PageBox, PDFDocument, PDFObject, PDFPage, Rotate } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const BASE = { ON: Option.some(false), OFF: Option.some(true), Unchanged: Option.none<boolean>() } as const;
const UNCHANGED = 'Unchanged' satisfies keyof typeof BASE;
const SINGULAR = ['Annots', 'B', 'StructParents'] as const;
const LISTED = ['Order', 'RBGroups', 'Locked', 'AS'] as const;
const AGREED = ['Name', 'Creator', 'Intent', 'ListMode'] as const;
const BOUNDARIES = { MediaBox: null, CropBox: null, BleedBox: null, TrimBox: null, ArtBox: null } as const satisfies Record<PageBox, null>;

// --- [MODELS] --------------------------------------------------------------------------

class Source extends Schema.Opaque<Source>()(Schema.Struct({ bytes: Schema.Uint8Array, password: Schema.optionalKey(Schema.String), pages: Schema.Int.pipe(Schema.NonEmptyArray, Schema.optionalKey) })) {}

const BaseState = Schema.Literals(Struct.keys(BASE));

// --- [OPERATIONS] ----------------------------------------------------------------------

const numbers = (array: PDFObject): ReadonlySet<number> => new Set(PdfObject.elements(array).map((item) => item.asIndirect()));

const restore = (target: PDFObject, held: PDFObject): void => {
    PdfObject.pairs(held).forEach(([key, value]) => {
        Option.liftPredicate(value, () => target.get(key).isNull()).pipe(
            Option.match({
                onNone: Function.constVoid,
                onSome: (missing) => {
                    target.put(key, missing);
                },
            }),
        );
    });
};

const configuration = (dictionary: PDFObject) => {
    const [shown, hidden] = [numbers(dictionary.get('ON')), numbers(dictionary.get('OFF'))];
    const base = Option.match(Schema.decodeUnknownOption(BaseState)(dictionary.get('BaseState').asName()), { onNone: () => BASE.ON, onSome: (state) => BASE[state] });
    return { base, off: (group: PDFObject): boolean => hidden.has(group.asIndirect()) || (!shown.has(group.asIndirect()) && Option.getOrElse(base, Function.constFalse)) };
};

const edit = (document: PDFDocument, pages: readonly number[], change: (page: PDFPage) => void) =>
    Document.ensurePages(document, pages).pipe(Effect.andThen(Effect.forEach(pages, (index) => Document.page(document, index).pipe(Effect.flatMap((page) => Effect.try({ try: () => change(page), catch: PdfError.from(ENGINE, `page ${index + 1}`) }))), { discard: true })), Effect.scoped);

const compose = Effect.fnUntraced(function* (parts: readonly { readonly document: PDFDocument; readonly pages: readonly number[] }[], options?: typeof Document.WriteOptions.cases.Full.Type) {
    const output = yield* Document.create();
    const carried = yield* Effect.forEach(parts, ({ document, pages }) =>
        Document.ensurePages(document, pages).pipe(
            Effect.andThen(Document.acquire(() => output.newGraftMap(), 'page assembly')),
            Effect.flatMap((graft) =>
                Effect.try({
                    try: () => {
                        pages.forEach((index) => {
                            graft.graftPage(-1, document, index);
                            PdfObject.present(document.findPage(index).get('Group')).pipe(
                                Option.match({
                                    onNone: Function.constVoid,
                                    onSome: (group) => {
                                        output.findPage(output.countPages() - 1).put('Group', graft.graftObject(group));
                                    },
                                }),
                            );
                        });
                        return { graft, properties: document.getTrailer().get('Root', 'OCProperties') };
                    },
                    catch: PdfError.from(ENGINE, 'page assembly'),
                }),
            ),
        ),
    );
    yield* Effect.try({
        try: () => {
            const sources = carried.filter(({ properties }) => properties.isDictionary()).map(({ graft, properties }) => ({ graft, groups: PdfObject.elements(properties.get('OCGs')), defaults: properties.get('D'), alternates: PdfObject.elements(properties.get('Configs')) }));
            Array.match(sources, {
                onEmpty: Function.constVoid,
                onNonEmpty: (nonEmpty) => {
                    const first = Array.headNonEmpty(nonEmpty);
                    const grafted = (graft: (typeof first)['graft'], objects: readonly PDFObject[]) => objects.map((object) => graft.graftObject(object));
                    output
                        .getTrailer()
                        .get('Root')
                        .put('OCProperties', {
                            OCGs: nonEmpty.flatMap(({ graft, groups }) => grafted(graft, groups)),
                            D: {
                                ...Record.fromIterableWith(
                                    AGREED.filter((key) => nonEmpty.every(({ defaults }) => !defaults.get(key).isNull() && defaults.get(key).toString() === first.defaults.get(key).toString())),
                                    (key) => [key, first.graft.graftObject(first.defaults.get(key))],
                                ),
                                ...Record.filter(
                                    {
                                        ...Record.fromIterableWith(LISTED, (key) => [key, nonEmpty.flatMap(({ graft, defaults }) => grafted(graft, PdfObject.elements(defaults.get(key))))]),
                                        OFF: nonEmpty.flatMap(({ graft, groups, defaults }) => grafted(graft, groups.filter(configuration(defaults).off))),
                                    },
                                    Array.isReadonlyArrayNonEmpty,
                                ),
                            },
                            ...Record.filter(
                                {
                                    Configs: nonEmpty.flatMap(({ graft, groups, alternates }) =>
                                        alternates.map((dictionary) => {
                                            const copied = graft.graftObject(dictionary);
                                            const { base, off } = configuration(dictionary);
                                            Option.match(base, {
                                                onNone: Function.constVoid,
                                                onSome: () => {
                                                    copied.put('BaseState', UNCHANGED);
                                                    copied.put(
                                                        'ON',
                                                        grafted(
                                                            graft,
                                                            groups.filter((group) => !off(group)),
                                                        ),
                                                    );
                                                    copied.put('OFF', grafted(graft, groups.filter(off)));
                                                },
                                            });
                                            return copied;
                                        }),
                                    ),
                                },
                                Array.isReadonlyArrayNonEmpty,
                            ),
                        });
                },
            });
        },
        catch: PdfError.from(ENGINE, 'optional content assembly'),
    });
    return yield* Document.save(output, options);
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Assembly = {
    Source,
    merge: Effect.fn('Assembly.merge')(function* (sources: Array.NonEmptyReadonlyArray<Source>, options?: typeof Document.WriteOptions.cases.Full.Type) {
        const parts = yield* Effect.forEach(sources, ({ bytes, password, pages }) => Effect.map(Document.open(bytes, password), (document) => ({ document, pages: pages ?? Document.indices(document) })));
        return yield* compose(parts, options);
    }, Effect.scoped),
    split: Effect.fn('Assembly.split')(function* ({ bytes, password }: Omit<Source, 'pages'>, groups: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, options?: typeof Document.WriteOptions.cases.Full.Type) {
        const document = yield* Document.open(bytes, password);
        return yield* Effect.forEach(groups, (pages) => compose([{ document, pages }], options));
    }, Effect.scoped),
    arrange: Effect.fn('Assembly.arrange')(function* (document: PDFDocument, order: Array.NonEmptyReadonlyArray<number>) {
        yield* Document.ensurePages(document, order);
        yield* Effect.try({
            try: () => {
                const catalog = document.getTrailer().get('Root').resolve();
                const names = catalog.get('Names');
                document.rearrangePages([...order]);
                const rebuilt = document.getTrailer().get('Root');
                restore(rebuilt, catalog);
                restore(rebuilt.get('Names'), names);
                Document.indices(document).reduce<HashSet.HashSet<number>>((seen, index) => {
                    const page = document.findPage(index);
                    const id = page.asIndirect();
                    return Option.match(
                        Option.liftPredicate(id, (held) => HashSet.has(seen, held)),
                        {
                            onNone: () => HashSet.add(seen, id),
                            onSome: () => {
                                const copied = document.newDictionary();
                                PdfObject.pairs(page).forEach(([key, value]) => {
                                    copied.put(key, value);
                                });
                                SINGULAR.forEach((key) => {
                                    copied.delete(key);
                                });
                                document.deletePage(index);
                                document.insertPage(index, document.addObject(copied));
                                return seen;
                            },
                        },
                    );
                }, HashSet.empty());
            },
            catch: PdfError.from(ENGINE, 'page arrangement'),
        });
    }),
    rotate: (document: PDFDocument, pages: readonly number[], rotation: Exclude<Rotate, 0>) =>
        edit(document, pages, (page) => {
            const object = page.getObject();
            object.put('Rotate', (((object.getInheritable('Rotate').asNumber() + rotation) % 360) + 360) % 360);
        }),
    setBoundaries: (document: PDFDocument, pages: readonly number[], boundaries: Partial<Readonly<Record<PageBox, Box>>>) =>
        Effect.flatMap(Document.mupdf, (mupdf) =>
            edit(document, pages, (page) => {
                const inverse = mupdf.Matrix.invert(page.getTransform());
                const owner = page.getObject();
                Struct.keys(BOUNDARIES).forEach((box) => {
                    Option.fromUndefinedOr(boundaries[box]).pipe(
                        Option.match({
                            onNone: Function.constVoid,
                            onSome: (rect) => {
                                owner.put(box, mupdf.Rect.transform(Document.box.set(rect), inverse));
                            },
                        }),
                    );
                });
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Assembly };
