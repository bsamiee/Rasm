import { Box } from '@rasm/vector/primitives/box';
import { Array, Bytes, Cause, Effect, Number, Optic, Option, Predicate, Record, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { PageBox, PDFDocument, PDFObject, PDFPage, Rect, Stream } from 'mupdf';
import { PdfError } from '#/errors';
import { PdfObject } from '#/pdf-object';
import { Qpdf } from '#/qpdf';

// --- [VALUES] --------------------------------------------------------------------------

const MUPDF = { streams: { compressed: { compress: true }, decompressed: { decompress: true } }, garbage: { collect: 'yes', compact: 'compact', deduplicate: 'deduplicate' }, appearance: { missing: 'yes', all: 'all' }, encryption: { keep: 'keep', remove: 'none' } } as const;
const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const APPEND_ONLY = 2;
const CONTAINERS: ReadonlySet<string> = new Set(['XRef', 'ObjStm']);
const BOXES = { MediaBox: true, CropBox: true, BleedBox: true, TrimBox: true, ArtBox: true } as const satisfies Record<PageBox, true>;

// --- [TYPES] ---------------------------------------------------------------------------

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

const origins = new WeakMap<PDFDocument, { readonly source: Uint8Array | Stream; readonly password: string | undefined }>();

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
    origins.set(document, { source, password });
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
                ...UndefinedOr.map(streams, (mode) => MUPDF.streams[mode]),
                ...Struct.renameKeys(flags, { compressFonts: 'compress-fonts', compressImages: 'compress-images', objectStreams: 'objstms', regenerateId: 'regenerate-id' }),
                ...Record.getSomes({
                    garbage: Option.fromUndefinedOr(garbage).pipe(Option.map((mode) => MUPDF.garbage[mode])),
                    appearance: Option.fromUndefinedOr(appearance).pipe(Option.map((mode) => MUPDF.appearance[mode])),
                    encrypt: Option.fromUndefinedOr(encryption).pipe(Option.map((mode) => MUPDF.encryption[mode])),
                }),
            }),
        'document write',
    ).pipe(Effect.map((buffer) => buffer.asUint8Array().slice()));

const carried = (target: PDFDocument, value: PDFObject): unknown => (value.isIndirect() ? target.newIndirect(value.asIndirect()) : (CARRIERS.find(([holds]) => holds(value))?.[1](target, value) ?? null));

const CARRIERS: readonly (readonly [holds: (value: PDFObject) => boolean, carry: (target: PDFDocument, value: PDFObject) => unknown])[] = [
    [(value) => value.isArray(), (target, value) => PdfObject.elements(value).map((item) => carried(target, item))],
    [(value) => value.isDictionary(), (target, value) => Record.fromEntries(PdfObject.entries(value).map(([key, item]) => [key, carried(target, item)]))],
    [(value) => value.isName(), (target, value) => target.newName(value.asName())],
    [(value) => value.isString(), (target, value) => target.newByteString(value.asByteString())],
    [(value) => value.isBoolean(), (_, value) => value.asBoolean()],
    [(value) => value.isInteger(), (target, value) => target.newInteger(value.asNumber())],
    [(value) => value.isNumber(), (target, value) => target.newReal(value.asNumber())],
];

const reserve = (document: PDFDocument, count: number): void =>
    Array.allocate(Number.max(count - document.countObjects(), 0))
        .keys()
        .forEach(() => {
            document.createObject();
        });

const contents = (object: PDFObject) => ({ object: object.resolve(), text: object.resolve().toString(), stream: object.isStream() ? object.readRawStream().asUint8Array().slice() : undefined });

const transfer = (document: PDFDocument, copy: PDFDocument): boolean => {
    reserve(copy, document.countObjects());
    const changed = Array.allocate(document.countObjects())
        .keys()
        .drop(1)
        .filter((number) => {
            const edited = contents(document.newIndirect(number));
            const held = contents(copy.newIndirect(number));
            const isSame = edited.text === held.text && (edited.stream === held.stream || (edited.stream !== undefined && held.stream !== undefined && Bytes.Equivalence(edited.stream, held.stream)));
            const isOwn = edited.object.isNull() && held.object.isDictionary() && CONTAINERS.has(held.object.get('Type').asName());
            return !(isSame || isOwn);
        })
        .toArray();
    changed.forEach((number) => {
        const { object, stream } = contents(document.newIndirect(number));
        const target = copy.newIndirect(number);
        Option.match(PdfObject.present(object), { onNone: () => copy.deleteObject(number), onSome: (present) => target.writeObject(carried(copy, present)) });
        UndefinedOr.map(stream, (bytes) => target.writeRawStream(bytes));
    });
    const entries = ['Root', 'Info'].filter((key) => document.getTrailer().get(key).toString() !== copy.getTrailer().get(key).toString());
    entries.forEach((key) => {
        copy.getTrailer().put(key, carried(copy, document.getTrailer().get(key)));
    });
    return changed.length + entries.length > 0;
};

const append = Effect.fnUntraced(function* (document: PDFDocument, options: Parameters<typeof write>[1] = {}) {
    const origin = origins.get(document);
    const copy = origin === undefined ? document : yield* open(origin.source, origin.password);
    const isChanged = yield* Effect.try({ try: () => origin === undefined || transfer(document, copy), catch: PdfError.from(ENGINE, 'document changes') });
    const source = origin !== undefined && !isChanged && Predicate.isUint8Array(origin.source) ? origin.source : yield* write(copy, origin !== undefined && copy.canBeSavedIncrementally() ? { ...options, incremental: true } : options);
    const written = yield* open(source, origin?.password);
    origins.set(document, { source, password: origin?.password });
    reserve(document, written.countObjects());
    return { source, written };
});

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
    save: Effect.fnUntraced(function* (document: PDFDocument, options?: typeof WriteOptions.Type) {
        const isAppendOnly = (document.getTrailer().get('Root', 'AcroForm', 'SigFlags').asNumber() & APPEND_ONLY) !== 0;
        return yield* WriteOptions.match(options ?? (isAppendOnly ? WriteOptions.cases.Incremental.make({}) : WriteOptions.cases.Full.make({})), {
            Full: Effect.fnUntraced(function* ({ _tag: _, subsetFonts, linearize, ...settings }) {
                const { written } = yield* append(document);
                yield* Effect.when(Effect.try({ try: () => written.subsetFonts(), catch: PdfError.from(ENGINE, 'font subsetting') }), Effect.succeed(subsetFonts === true));
                const bytes = yield* write(written, settings);
                return linearize === true ? yield* Qpdf.linearize(bytes) : bytes;
            }),
            Incremental: ({ _tag: _, ...settings }) => Effect.map(append(document, settings), ({ source }) => source),
        });
    }, Effect.scoped),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Document };
