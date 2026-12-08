import type { Box } from '@rasm/vector/primitives/box';
import { Array, Cause, Effect, Function, Option, Record, Schema, Struct } from 'effect';
import type { PageBox, PDFDocument, PDFGraftMap, PDFObject, PDFPage, Rotate } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const BASE = { ON: Option.some(false), OFF: Option.some(true), Unchanged: Option.none<boolean>() } as const;
const UNCHANGED = 'Unchanged' satisfies keyof typeof BASE;
const SINGULAR = ['Annots', 'B', 'StructParents'] as const;
const LISTED = ['Order', 'RBGroups', 'Locked', 'AS'] as const;
const AGREED = ['Name', 'Creator', 'Intent', 'ListMode'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Source extends Schema.Opaque<Source>()(Schema.Struct({ bytes: Schema.Uint8Array, password: Schema.optionalKey(Schema.String), pages: Schema.Int.pipe(Schema.NonEmptyArray, Schema.optionalKey) })) {}

const BaseState = Schema.Literals(Struct.keys(BASE));

// --- [OPERATIONS] ----------------------------------------------------------------------

const items = (array: PDFObject): readonly PDFObject[] =>
    Array.allocate(array.length)
        .keys()
        .map((index) => array.get(index))
        .toArray();

const numbers = (array: PDFObject): ReadonlySet<number> => new Set(items(array).map((item) => item.asIndirect()));

const grafted = (graft: PDFGraftMap, objects: readonly PDFObject[]): readonly PDFObject[] => objects.map((object) => graft.graftObject(object));

const restore = (target: PDFObject, held: PDFObject): void => {
    held.forEach((value, key) => {
        if (target.get(key).isNull()) {
            target.put(key, value);
        }
    });
};

const configuration = (dictionary: PDFObject) => {
    const [shown, hidden] = [numbers(dictionary.get('ON')), numbers(dictionary.get('OFF'))];
    const base = Option.match(Schema.decodeUnknownOption(BaseState)(dictionary.get('BaseState').asName()), { onNone: () => BASE.ON, onSome: (state) => BASE[state] });
    return { base, off: (group: PDFObject): boolean => hidden.has(group.asIndirect()) || (!shown.has(group.asIndirect()) && Option.getOrElse(base, Function.constFalse)) };
};

const within = (document: PDFDocument, pages: readonly number[]): Effect.Effect<void, Cause.NoSuchElementError> =>
    Array.head(Array.fromIterable(new Set(pages).difference(new Set(Document.indices(document))))).pipe(
        Option.map((index) => Effect.fail(new Cause.NoSuchElementError(`page index ${index} outside a document of ${document.countPages()} pages`))),
        Effect.transposeOption,
        Effect.asVoid,
    );

const edit = (document: PDFDocument, pages: readonly number[], change: (page: PDFPage) => void): Effect.Effect<void, PdfError | Cause.NoSuchElementError> =>
    within(document, pages).pipe(Effect.andThen(Effect.forEach(pages, (index) => Document.page(document, index).pipe(Effect.flatMap((page) => Effect.try({ try: () => change(page), catch: PdfError.of(ENGINE, `page ${index + 1}`) }))), { discard: true })), Effect.scoped);

const compose = Effect.fnUntraced(function* (parts: readonly { readonly document: PDFDocument; readonly pages: readonly number[] }[], options?: typeof Document.WriteOptions.cases.Full.Type) {
    const output = yield* Document.create();
    const carried = yield* Effect.forEach(parts, ({ document, pages }) =>
        within(document, pages).pipe(
            Effect.andThen(Document.acquire(() => output.newGraftMap(), 'page assembly')),
            Effect.flatMap((graft) =>
                Effect.try({
                    try: () => {
                        pages.forEach((index) => {
                            graft.graftPage(-1, document, index);
                            const group = document.findPage(index).get('Group');
                            if (!group.isNull()) {
                                output.findPage(output.countPages() - 1).put('Group', graft.graftObject(group));
                            }
                        });
                        return { graft, properties: document.getTrailer().get('Root', 'OCProperties') };
                    },
                    catch: PdfError.of(ENGINE, 'page assembly'),
                }),
            ),
        ),
    );
    yield* Effect.try({
        try: () => {
            const sources = carried.filter(({ properties }) => properties.isDictionary()).map(({ graft, properties }) => ({ graft, groups: items(properties.get('OCGs')), defaults: properties.get('D'), alternates: items(properties.get('Configs')) }));
            if (Array.isReadonlyArrayNonEmpty(sources)) {
                const first = Array.headNonEmpty(sources);
                output
                    .getTrailer()
                    .get('Root')
                    .put('OCProperties', {
                        OCGs: sources.flatMap(({ graft, groups }) => grafted(graft, groups)),
                        D: {
                            ...Record.fromIterableWith(
                                AGREED.filter((key) => sources.every(({ defaults }) => !defaults.get(key).isNull() && defaults.get(key).toString() === first.defaults.get(key).toString())),
                                (key) => [key, first.graft.graftObject(first.defaults.get(key))],
                            ),
                            ...Record.filter(
                                {
                                    ...Record.fromIterableWith(LISTED, (key) => [key, sources.flatMap(({ graft, defaults }) => grafted(graft, items(defaults.get(key))))]),
                                    OFF: sources.flatMap(({ graft, groups, defaults }) => grafted(graft, groups.filter(configuration(defaults).off))),
                                },
                                Array.isReadonlyArrayNonEmpty,
                            ),
                        },
                        ...Record.filter(
                            {
                                Configs: sources.flatMap(({ graft, groups, alternates }) =>
                                    alternates.map((dictionary) => {
                                        const copied = graft.graftObject(dictionary);
                                        const { base, off } = configuration(dictionary);
                                        if (Option.isSome(base)) {
                                            copied.put('BaseState', UNCHANGED);
                                            copied.put(
                                                'ON',
                                                grafted(
                                                    graft,
                                                    groups.filter((group) => !off(group)),
                                                ),
                                            );
                                            copied.put('OFF', grafted(graft, groups.filter(off)));
                                        }
                                        return copied;
                                    }),
                                ),
                            },
                            Array.isReadonlyArrayNonEmpty,
                        ),
                    });
            }
        },
        catch: PdfError.of(ENGINE, 'optional content assembly'),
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
        yield* within(document, order);
        yield* Effect.try({
            try: () => {
                const catalog = document.getTrailer().get('Root').resolve();
                const names = catalog.get('Names');
                document.rearrangePages([...order]);
                const rebuilt = document.getTrailer().get('Root');
                restore(rebuilt, catalog);
                restore(rebuilt.get('Names'), names);
                const seen = new Set<number>();
                Document.indices(document).forEach((index) => {
                    const page = document.findPage(index);
                    if (seen.has(page.asIndirect())) {
                        const copied = document.newDictionary();
                        page.forEach((value, key) => {
                            copied.put(key, value);
                        });
                        SINGULAR.forEach((key) => {
                            copied.delete(key);
                        });
                        document.deletePage(index);
                        document.insertPage(index, document.addObject(copied));
                    }
                    seen.add(page.asIndirect());
                });
            },
            catch: PdfError.of(ENGINE, 'page arrangement'),
        });
    }),
    rotate: (document: PDFDocument, pages: readonly number[], rotation: Exclude<Rotate, 0>) =>
        edit(document, pages, (page) => {
            const object = page.getObject();
            object.put('Rotate', (((object.getInheritable('Rotate').asNumber() + rotation) % 360) + 360) % 360);
        }),
    setBoundaries: Effect.fn('Assembly.setBoundaries')(function* (document: PDFDocument, pages: readonly number[], boundaries: Partial<Readonly<Record<PageBox, Box>>>) {
        const engine = yield* Document.mupdf;
        yield* edit(document, pages, (page) => {
            const inverse = engine.Matrix.invert(page.getTransform());
            Record.toEntries<string, Box>(boundaries).forEach(([box, rectangle]) => {
                page.getObject().put(box, engine.Rect.transform([rectangle.minX, rectangle.minY, rectangle.maxX, rectangle.maxY], inverse));
            });
        });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Assembly };
