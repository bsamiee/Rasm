import { Box } from '@rasm/vector/primitives/box';
import { Array, Cause, Effect, Number, Optic, Option, Record, Schema, type Scope, Struct } from 'effect';
import type { PageBox, PDFDocument, PDFPage, Rect, Stream } from 'mupdf';
import { PdfError } from '#/errors';
import { Qpdf } from '#/qpdf';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MUPDF = {
    streams: { compressed: { compress: true }, decompressed: { decompress: true } },
    garbage: { collect: 'yes', compact: 'compact', deduplicate: 'deduplicate' },
    appearance: { missing: 'yes', all: 'all' },
    encryption: { keep: 'keep', remove: 'none' },
} as const;
const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const BOXES = { MediaBox: true, CropBox: true, BleedBox: true, TrimBox: true, ArtBox: true } as const satisfies Record<PageBox, true>;

// --- [MODELS] --------------------------------------------------------------------------

const Rewrite = {
    streams: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.streams))),
    compressFonts: Schema.optionalKey(Schema.Boolean),
    compressImages: Schema.optionalKey(Schema.Boolean),
    clean: Schema.optionalKey(Schema.Boolean),
    sanitize: Schema.optionalKey(Schema.Boolean),
    objectStreams: Schema.optionalKey(Schema.Boolean),
    appearance: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.appearance))),
};

const WriteOptions = Schema.TaggedUnion({
    Full: {
        ...Rewrite,
        garbage: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.garbage))),
        encryption: Schema.optionalKey(Schema.Literals(Struct.keys(MUPDF.encryption))),
        regenerateId: Schema.optionalKey(Schema.Boolean),
        subsetFonts: Schema.optionalKey(Schema.Boolean),
        linearize: Schema.optionalKey(Schema.Boolean),
    },
    Incremental: Rewrite,
});

const Boundary = Schema.Literals(Struct.keys(BOXES));

// --- [OPERATIONS] ----------------------------------------------------------------------

const mupdf = Effect.tryPromise({ try: () => import('mupdf'), catch: PdfError.from({ _tag: 'Unavailable' }, 'mupdf') });

const box = Optic.makeIso<Rect, Box>(
    ([minX, minY, maxX, maxY]) => Box.fromBounds({ minX, minY, maxX, maxY }),
    ({ minX, minY, maxX, maxY }) => [minX, minY, maxX, maxY],
);

const acquire = <A extends { destroy(): void }>(create: () => A, subject: string, reason: PdfError['reason'] = ENGINE): Effect.Effect<A, PdfError, Scope.Scope> => Effect.acquireRelease(Effect.try({ try: create, catch: PdfError.from(reason, subject) }), (resource) => Effect.sync(() => resource.destroy()));

const open = Effect.fnUntraced(function* (source: Uint8Array | Stream, password?: string) {
    const engine = yield* mupdf;
    const opened = yield* acquire(() => engine.PDFDocument.openDocument(source), 'document', { _tag: 'Malformed' });
    const document = yield* Effect.fromNullishOr(opened.asPDF()).pipe(Effect.mapError(PdfError.from({ _tag: 'Malformed' }, 'document')));
    yield* Effect.when(
        PdfError.of({ _tag: 'PasswordRequired' }, 'document'),
        Effect.sync(() => document.needsPassword() && password === undefined),
    );
    yield* Effect.when(
        PdfError.of({ _tag: 'PasswordRejected' }, 'document'),
        Effect.sync(() => password !== undefined && document.needsPassword() && document.authenticatePassword(password) === 0),
    );
    return document;
});

const ensurePages = (document: PDFDocument, pages: readonly number[]): Effect.Effect<void, Cause.NoSuchElementError> => {
    const count = document.countPages();
    return Array.findFirst(pages, (index) => !Number.Number.isInteger(index) || !Number.between(index, { minimum: 0, maximum: count - 1 })).pipe(
        Option.map((index) => new Cause.NoSuchElementError(count === 0 ? `page index ${index} outside empty document` : `page index ${index} outside 0..${count - 1}`)),
        Effect.transposeOption,
        Effect.asVoid,
    );
};

const write = (document: PDFDocument, { streams, garbage, appearance, encryption, ...flags }: Omit<typeof WriteOptions.cases.Full.Type, '_tag' | 'subsetFonts' | 'linearize'> & { readonly incremental?: true }): Effect.Effect<Uint8Array, PdfError, Scope.Scope> =>
    acquire(
        () =>
            document.saveToBuffer({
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
            }),
        'document write',
    ).pipe(Effect.map((buffer) => buffer.asUint8Array().slice()));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Document = {
    WriteOptions,
    Boundary,
    mupdf,
    acquire,
    open,
    stream: (reader: ConstructorParameters<typeof Stream>[0]) => Effect.flatMap(mupdf, (engine) => acquire(() => new engine.Stream(reader), 'document stream')),
    create: () => Effect.flatMap(mupdf, (engine) => acquire(() => new engine.PDFDocument(), 'document')),
    ensurePages,
    page: (document: PDFDocument, index: number): Effect.Effect<PDFPage, PdfError | Cause.NoSuchElementError, Scope.Scope> => ensurePages(document, [index]).pipe(Effect.andThen(acquire(() => document.loadPage(index), `page ${index + 1}`))),
    indices: (document: PDFDocument): readonly number[] => Array.allocate(document.countPages()).keys().toArray(),
    box,
    boundaries: (loaded: PDFPage): Record<PageBox, Box> => Record.fromIterableWith(Boundary.literals, (boundary) => [boundary, box.get(loaded.getBounds(boundary))]),
    save: (document: PDFDocument, options: typeof WriteOptions.Type = WriteOptions.cases.Full.make({})): Effect.Effect<Uint8Array, PdfError> =>
        WriteOptions.match(options, {
            Full: Effect.fnUntraced(function* ({ _tag: _, subsetFonts, linearize, ...written }) {
                const source =
                    subsetFonts === true
                        ? yield* write(document, Record.getSomes({ encryption: Option.fromUndefinedOr(written.encryption) })).pipe(
                              Effect.flatMap((bytes) => open(bytes)),
                              Effect.tap((copy) => Effect.try({ try: () => copy.subsetFonts(), catch: PdfError.from(ENGINE, 'font subsetting') })),
                          )
                        : document;
                const bytes = yield* write(source, written);
                return linearize === true ? yield* Qpdf.linearize(bytes) : bytes;
            }),
            Incremental: ({ _tag: _, ...written }) => write(document, { ...written, incremental: true }),
        }).pipe(Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Document };
