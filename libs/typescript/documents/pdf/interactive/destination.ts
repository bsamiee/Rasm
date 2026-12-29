import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Number, Option, Record, Schema, Struct } from 'effect';
import type { LinkDestType, PDFDocument, PDFObject } from 'mupdf';
import type { PdfDocument } from '#/document';
import type { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const PERCENT = 100;
const UNSET = { chapter: 0, ...Struct.Record(['x', 'y', 'width', 'height', 'zoom'], Number.Number.NaN) } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.optionalKey(Schema.Finite);

const View = Schema.TaggedUnion({
    XYZ: { left: Coordinate, top: Coordinate, zoom: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.optionalKey) },
    ...Struct.Record(['Fit', 'FitB'], {}),
    ...Struct.Record(['FitH', 'FitBH'], { top: Coordinate }),
    ...Struct.Record(['FitV', 'FitBV'], { left: Coordinate }),
    FitR: { bounds: Box },
} satisfies Record<LinkDestType, Schema.Struct.Fields>);

const Cases = Schema.TaggedUnion({ External: { uri: Schema.URL }, Internal: { page: Schema.Natural, view: View } });

const Destination = Object.assign(Cases, {
    View,
    address: (pdf: PDFDocument, destination: typeof Cases.Type): string => Cases.match(destination, { External: ({ uri }) => uri.href, Internal: ({ page, view }) => pdf.formatLinkURI({ ...UNSET, type: view._tag, page, ...coordinates(view) }) }),
    resolve: (pdf: PDFDocument, address: string): Option.Option<typeof Cases.Type> =>
        Option.fromNullOr(URL.parse(address)).pipe(
            Option.map((uri): typeof Cases.Type => Cases.cases.External.make({ uri })),
            Option.orElse(() => {
                const { type, page, x, y, width, height, zoom } = pdf.resolveLinkDestination(address);
                const anchor = Record.filter({ left: x, top: y, zoom: zoom / PERCENT }, Number.Number.isFinite);
                return page < 0 ? Option.none() : Option.map(decodeView({ _tag: type, ...anchor, bounds: { x, y, width, height } }), (view) => Cases.cases.Internal.make({ page, view }));
            }),
        ),
    requirePages: (document: PdfDocument, destinations: readonly (typeof Cases.Type)[]): Effect.Effect<void, PdfError> => Effect.forEach(Array.dedupe(destinations.filter(Cases.guards.Internal).map(Struct.get('page'))), (page) => Effect.scoped(document.page(page)), { discard: true }),
    writeFitB: (holder: PDFObject, destination: typeof Cases.Type | undefined): void =>
        [holder.get('Dest'), holder.get('A', 'D')]
            .filter((entry) => entry.isArray() && destination !== undefined && Cases.guards.Internal(destination) && View.guards.FitB(destination.view))
            .forEach((entry) => {
                entry.put(1, 'FitB');
            }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeView = Schema.decodeUnknownOption(View);

const coordinates = (view: typeof View.Type) => (View.guards.FitR(view) ? Struct.pick(view.bounds, ['x', 'y', 'width', 'height']) : { ...('left' in view && { x: view.left }), ...('top' in view && { y: view.top }), ...('zoom' in view && { zoom: view.zoom * PERCENT }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
