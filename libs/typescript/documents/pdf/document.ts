import { Box } from '@rasm/vector/box';
import { Array, Cause, Effect, Number, Option, Record, Schema, type Scope, Struct } from 'effect';
import type { PageBox, PDFDocument, PDFPage } from 'mupdf';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUPDF = {
    streams: { compressed: { compress: true }, decompressed: { decompress: true } },
    garbage: { collect: 'yes', compact: 'compact', deduplicate: 'deduplicate' },
    appearance: { missing: 'yes', all: 'all' },
    encryption: { keep: 'keep', remove: 'none' },
} as const;
const BOXES = { MediaBox: true, CropBox: true, BleedBox: true, TrimBox: true, ArtBox: true } as const satisfies Record<PageBox, true>;

// --- [MODELS] --------------------------------------------------------------------------

class WriteOptions extends Schema.Opaque<WriteOptions>()(
    Schema.Struct({
        streams: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.streams))),
        compressFonts: Schema.optionalKey(Schema.Boolean),
        compressImages: Schema.optionalKey(Schema.Boolean),
        garbage: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.garbage))),
        clean: Schema.optionalKey(Schema.Boolean),
        sanitize: Schema.optionalKey(Schema.Boolean),
        objectStreams: Schema.optionalKey(Schema.Boolean),
        incremental: Schema.optionalKey(Schema.Boolean),
        appearance: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.appearance))),
        encryption: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.encryption))),
        regenerateId: Schema.optionalKey(Schema.Boolean),
        subsetFonts: Schema.optionalKey(Schema.Boolean),
    }),
) {}

const Boundary = Schema.Literals(Struct.keys(BOXES));

// --- [OPERATIONS] ----------------------------------------------------------------------

const mupdf = Effect.tryPromise({ try: () => import('mupdf'), catch: PdfError.of({ _tag: 'Unavailable' }, 'mupdf') });

const acquire = <A extends { destroy(): void }>(create: () => A, subject: string): Effect.Effect<A, PdfError, Scope.Scope> => Effect.acquireRelease(Effect.try({ try: create, catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, subject) }), (resource) => Effect.sync(() => resource.destroy()));

const open = Effect.fnUntraced(function* (bytes: Uint8Array, password?: string) {
    const malformed = PdfError.of({ _tag: 'Malformed' }, 'document');
    const engine = yield* mupdf;
    const opened = yield* Effect.acquireRelease(Effect.try({ try: () => engine.PDFDocument.openDocument(bytes, 'application/pdf'), catch: malformed }), (document) => Effect.sync(() => document.destroy()));
    const document = yield* Effect.fromNullishOr(opened.asPDF()).pipe(Effect.mapError(() => malformed()));
    yield* Effect.when(
        PdfError.of({ _tag: 'PasswordRequired' }, 'document')(),
        Effect.sync(() => document.needsPassword() && password === undefined),
    );
    yield* Effect.when(
        PdfError.of({ _tag: 'PasswordRejected' }, 'document')(),
        Effect.sync(() => password !== undefined && document.needsPassword() && document.authenticatePassword(password) === 0),
    );
    return document;
});

const page = (document: PDFDocument, index: number): Effect.Effect<PDFPage, PdfError | Cause.NoSuchElementError, Scope.Scope> =>
    Effect.succeed(document.countPages()).pipe(
        Effect.filterOrFail(
            (count) => Number.Number.isInteger(index) && Number.between(index, { minimum: 0, maximum: count - 1 }),
            (count) => new Cause.NoSuchElementError(`page index ${index} outside a document of ${count} pages`),
        ),
        Effect.andThen(acquire(() => document.loadPage(index), `page ${index + 1}`)),
    );

const save = Effect.fnUntraced(function* (document: PDFDocument, { streams, garbage, appearance, encryption, subsetFonts, ...flags }: WriteOptions = {}) {
    yield* Effect.when(Effect.try({ try: () => document.subsetFonts(), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, 'font subsetting') }), Effect.succeed(subsetFonts === true));
    const written = {
        ...Option.fromUndefinedOr(streams).pipe(
            Option.map((mode) => MUPDF.streams[mode]),
            Option.getOrUndefined,
        ),
        ...Struct.renameKeys(flags, { compressFonts: 'compress-fonts', compressImages: 'compress-images', objectStreams: 'objstms', regenerateId: 'regenerate-id' }),
        ...Record.getSomes({
            garbage: Option.fromUndefinedOr(garbage).pipe(Option.map((mode) => MUPDF.garbage[mode])),
            appearance: Option.fromUndefinedOr(appearance).pipe(Option.map((mode) => MUPDF.appearance[mode])),
            encrypt: Option.fromUndefinedOr(encryption).pipe(Option.map((mode) => MUPDF.encryption[mode])),
        }),
    };
    const buffer = yield* acquire(() => document.saveToBuffer(written), 'document write');
    return buffer.asUint8Array().slice();
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Document = {
    WriteOptions,
    Boundary,
    mupdf,
    acquire,
    open,
    create: () => Effect.flatMap(mupdf, (engine) => acquire(() => new engine.PDFDocument(), 'document')),
    page,
    indices: (document: PDFDocument): readonly number[] => Array.allocate(document.countPages()).keys().toArray(),
    boundaries: (loaded: PDFPage): Record<PageBox, Box> =>
        Record.fromIterableWith(Boundary.literals, (box) => {
            const [minX, minY, maxX, maxY] = loaded.getBounds(box);
            return [box, Box.fromBounds({ minX, minY, maxX, maxY })];
        }),
    save,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Document };
