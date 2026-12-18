import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { LinkDestType, OutlineIterator, PDFDocument, PDFObject } from 'mupdf';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';

// --- [TYPES] ---------------------------------------------------------------------------

type Encoded = Schema.Struct.Encoded<typeof fields> & { readonly children: readonly Encoded[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const PERCENT = 100;
const STYLES = { Decimal: 'PAGE_LABEL_DECIMAL', RomanUpper: 'PAGE_LABEL_ROMAN_UC', RomanLower: 'PAGE_LABEL_ROMAN_LC', LetterUpper: 'PAGE_LABEL_ALPHA_UC', LetterLower: 'PAGE_LABEL_ALPHA_LC' } as const satisfies Record<string, keyof typeof PDFDocument>;

// --- [MODELS] --------------------------------------------------------------------------

const Coordinate = Schema.optionalKey(Schema.Finite);

const View = Schema.TaggedUnion({
    XYZ: { left: Coordinate, top: Coordinate, zoom: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey) },
    Fit: {},
    FitB: {},
    FitH: { top: Coordinate },
    FitBH: { top: Coordinate },
    FitV: { left: Coordinate },
    FitBV: { left: Coordinate },
    FitR: { bounds: Box },
} satisfies Record<LinkDestType, Schema.Struct.Fields>);

const Target = Schema.TaggedUnion({ External: { uri: Schema.URL }, Internal: { page: Schema.Natural, view: View } });

const fields = { title: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Target), open: Schema.Boolean };

class Item extends Schema.Opaque<Item>()(Schema.Struct({ ...fields, children: Schema.Array(Schema.suspend((): Schema.Codec<Item, Encoded> => Item)) })) {}

class Range extends Schema.Opaque<Range>()(Schema.Struct({ start: Schema.Natural, style: Schema.Literals(Struct.keys(STYLES)).pipe(Schema.optionalKey), prefix: Schema.optionalKey(Schema.String), first: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).pipe(Schema.optionalKey) })) {}

const Ranges = Schema.Array(Range).check(Schema.makeFilter((ranges) => new Set(ranges.map(({ start }) => start)).size === ranges.length || 'page label ranges starting on distinct pages'));

class Link extends Schema.Opaque<Link>()(Schema.Struct({ bounds: Box, target: Schema.Option(Target) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownOption(View);
const decodeRanges = Schema.decodeEffect(Ranges);

const finite = (value: number): Option.Option<number> => Option.liftPredicate(value, Number.Number.isFinite);

const coordinates = View.match({
    XYZ: ({ left = Number.Number.NaN, top = Number.Number.NaN, zoom = Number.Number.NaN }) => ({ x: left, y: top, zoom: zoom * PERCENT }),
    Fit: () => ({}),
    FitB: () => ({}),
    FitH: ({ top = Number.Number.NaN }) => ({ y: top }),
    FitBH: ({ top = Number.Number.NaN }) => ({ y: top }),
    FitV: ({ left = Number.Number.NaN }) => ({ x: left }),
    FitBV: ({ left = Number.Number.NaN }) => ({ x: left }),
    FitR: ({ bounds: { x, y, width, height } }) => ({ x, y, width, height }),
});

const uri = (document: PDFDocument, target: typeof Target.Type): string =>
    Target.match(target, { External: ({ uri: { href } }) => href, Internal: ({ page, view }): string => document.formatLinkURI({ type: view._tag, chapter: 0, page, x: Number.Number.NaN, y: Number.Number.NaN, width: Number.Number.NaN, height: Number.Number.NaN, zoom: Number.Number.NaN, ...coordinates(view) }) });

const destination = (document: PDFDocument, link: string): Option.Option<typeof Target.Type> =>
    Option.match(Option.fromNullOr(URL.parse(link)), {
        onSome: (external) => Option.some(Target.cases.External.make({ uri: external })),
        onNone: () => {
            const { type, page, x, y, width, height, zoom } = document.resolveLinkDestination(link);
            return Option.liftPredicate(page, Number.isGreaterThanOrEqualTo(0)).pipe(
                Option.flatMap((resolved) =>
                    decodeView({
                        _tag: type,
                        ...finite(x).pipe(
                            Option.map((left) => ({ left })),
                            Option.getOrUndefined,
                        ),
                        ...finite(y).pipe(
                            Option.map((top) => ({ top })),
                            Option.getOrUndefined,
                        ),
                        ...finite(zoom).pipe(
                            Option.map((scale) => ({ zoom: scale / PERCENT })),
                            Option.getOrUndefined,
                        ),
                        ...Option.all([finite(x), finite(y), finite(width), finite(height)]).pipe(
                            Option.map(([left, top, across, down]) => ({ bounds: Box.make({ x: left, y: top, width: across, height: down }) })),
                            Option.getOrUndefined,
                        ),
                    }).pipe(Option.map((view) => Target.cases.Internal.make({ page: resolved, view }))),
                ),
            );
        },
    });

const pages = Target.match({ External: (): readonly number[] => [], Internal: ({ page }) => [page] });

const read = (document: PDFDocument, outline: NonNullable<ReturnType<PDFDocument['loadOutline']>>): readonly Item[] =>
    outline.map(({ title, uri: link, open, down }) =>
        Item.make({
            ...UndefinedOr.map(title, (text) => ({ title: text })),
            ...Option.fromUndefinedOr(link).pipe(
                Option.flatMap((text) => destination(document, text)),
                Option.map((target) => ({ target })),
                Option.getOrUndefined,
            ),
            open,
            children: read(document, down ?? []),
        }),
    );

const targets = (items: readonly Item[]): readonly (typeof Target.Type)[] => items.flatMap(({ target, children }) => [...Option.toArray(Option.fromUndefinedOr(target)), ...targets(children)]);

const place = (document: PDFDocument, iterator: OutlineIterator, items: readonly Item[]): void => {
    items.forEach(({ title, target, open, children }) => {
        const entry = { title, uri: UndefinedOr.map(target, (destined) => uri(document, destined)), open };
        iterator.insert(entry);
        iterator.prev();
        iterator.down();
        place(document, iterator, children);
        iterator.up();
        iterator.update(entry);
        iterator.next();
    });
};

const fitBounds = (document: PDFDocument, holder: PDFObject, target: typeof Target.Type | undefined): void => {
    [holder.get('Dest'), holder.get('A', 'D')]
        .filter((held) => held.isArray() && Target.guards.Internal(target) && View.guards.FitB(target.view))
        .forEach((held) => {
            held.put(1, document.newName('FitB'));
        });
};

const settle = (document: PDFDocument, owner: PDFObject, items: readonly Item[]): void => {
    Array.zip(
        Array.unfold(owner.get('First'), (entry) => Option.map(PdfObject.present(entry), (held) => [held, held.get('Next')] as const)),
        items,
    ).forEach(([entry, { target, children }]) => {
        fitBounds(document, entry, target);
        settle(document, entry, children);
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Navigation = {
    View,
    Target,
    Item,
    Range,
    Link,
    outline: Effect.fn('Navigation.outline')(function* (document: PDFDocument) {
        return yield* Effect.try({ try: () => read(document, document.loadOutline() ?? []), catch: PdfError.from(ENGINE, 'outline') });
    }),
    setOutline: Effect.fn('Navigation.setOutline')(function* (document: PDFDocument, items: readonly Item[]) {
        yield* Document.ensurePages(document, targets(items).flatMap(pages));
        const iterator = yield* Document.acquire(() => document.outlineIterator(), 'outline');
        yield* Effect.try({
            try: () => {
                Array.allocate(document.loadOutline()?.length ?? 0)
                    .keys()
                    .forEach(() => {
                        iterator.delete();
                    });
                place(document, iterator, items);
                Option.toArray(PdfObject.present(document.getTrailer().get('Root', 'Outlines'))).forEach((outlines) => {
                    settle(document, outlines, items);
                });
            },
            catch: PdfError.from(ENGINE, 'outline'),
        });
    }, Effect.scoped),
    labels: Effect.fn('Navigation.labels')(function* (document: PDFDocument) {
        const mupdf = yield* Document.mupdf;
        return yield* Effect.try({
            try: () =>
                PdfObject.numberTree(document.getTrailer().get('Root', 'PageLabels')).map(([start, range]) =>
                    Range.make({
                        start,
                        ...Record.findFirst(STYLES, (member) => mupdf.PDFDocument[member] === range.get('S').asName()).pipe(
                            Option.map(([style]) => ({ style })),
                            Option.getOrUndefined,
                        ),
                        ...PdfObject.text(range.get('P')).pipe(
                            Option.map((prefix) => ({ prefix })),
                            Option.getOrUndefined,
                        ),
                        ...Option.liftPredicate(range.get('St'), (first) => first.isNumber()).pipe(
                            Option.map((first) => ({ first: first.asNumber() })),
                            Option.getOrUndefined,
                        ),
                    }),
                ),
            catch: PdfError.from(ENGINE, 'page labels'),
        });
    }),
    setLabels: Effect.fn('Navigation.setLabels')(function* (document: PDFDocument, ranges: readonly Range[]) {
        const decoded = yield* decodeRanges(ranges);
        yield* Document.ensurePages(
            document,
            decoded.map(({ start }) => start),
        );
        const mupdf = yield* Document.mupdf;
        yield* Effect.try({
            try: () => {
                document.getTrailer().get('Root').delete('PageLabels');
                decoded.forEach(({ start, style, prefix, first }) => {
                    document.setPageLabels(start, UndefinedOr.match(style, { onUndefined: () => mupdf.PDFDocument.PAGE_LABEL_NONE, onDefined: (named) => mupdf.PDFDocument[STYLES[named]] }), prefix, first);
                });
            },
            catch: PdfError.from(ENGINE, 'page labels'),
        });
    }),
    links: Effect.fn('Navigation.links')(function* (document: PDFDocument, index: number) {
        const page = yield* Document.page(document, index);
        return yield* Effect.try({ try: () => page.getLinks().map((link) => Link.make({ bounds: Document.box.get(link.getBounds()), target: destination(document, link.getURI()) })), catch: PdfError.from(ENGINE, `page ${index + 1} links`) });
    }, Effect.scoped),
    link: Effect.fn('Navigation.link')(function* (document: PDFDocument, index: number, { bounds, target }: { readonly bounds: Box; readonly target: typeof Target.Type }) {
        yield* Document.ensurePages(document, pages(target));
        const page = yield* Document.page(document, index);
        yield* Effect.try({
            try: () => {
                page.createLink(Document.box.set(bounds), uri(document, target));
                const annotations = page.getObject().get('Annots');
                fitBounds(document, annotations.get(annotations.length - 1), target);
            },
            catch: PdfError.from(ENGINE, `page ${index + 1} link`),
        });
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Navigation };
