import { Array, Context, Data, Effect, Filter, Layer, Number, Option, Order, Predicate, Record, Result, Schema, type Scope, String, Struct } from 'effect';
import { type BlendMode, ColorSpace, Device, Document, enableICC, type Image, Matrix, Page, type PageBox, PDFDocument, type PDFObject, type PDFPage, type Pixmap, Rect, StrokeState } from 'mupdf';
import { find } from 'papersizes-guide';
import { type FillFormOptions, fillForm, type FlattenFormOptions, flattenForm, type FormFillValue, initNodeDecompression_parser, listSignatures, readFormFields } from 'pdfnative';
import { PdfError } from '#/errors';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

interface OutlineItem {
    readonly title: Option.Option<string>;
    readonly uri: Option.Option<string>;
    readonly page: Option.Option<number>;
    readonly open: boolean;
    readonly children: readonly OutlineItem[];
}

interface SaveOptions {
    readonly clean?: boolean;
    readonly compress?: boolean;
    readonly linearize?: boolean;
    readonly garbage?: 0 | 1 | 2 | 3 | 4;
    readonly subsetFonts?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEPARATION_NAME = /^Separation\([^,]+,(?<spot>[^)]+)\)$/u;
const SUBSET_PREFIX = /^[A-Z]{6}\+/u;
const FONT_FILES = ['FontFile', 'FontFile2', 'FontFile3'];
const COLOR_SPACES = { rgb: ColorSpace.DeviceRGB, cmyk: ColorSpace.DeviceCMYK, gray: ColorSpace.DeviceGray };
const ENCODINGS = { png: (pixmap: Pixmap) => pixmap.asPNG(), jpeg: (pixmap: Pixmap, quality: number) => pixmap.asJPEG(quality, false), raw: (pixmap: Pixmap) => pixmap.getPixels() };

// --- [MODELS] --------------------------------------------------------------------------

type Mark = Data.TaggedEnum<{
    Paint: ReturnType<typeof readPaint> & { readonly width: Option.Option<number> };
    Image: ReturnType<typeof readPaint> & ReturnType<typeof readImage>;
    Group: ReturnType<typeof readPaint> & { readonly blend: BlendMode; readonly isolated: boolean; readonly knockout: boolean };
    Mask: { readonly luminosity: boolean };
}>;

const Mark = Data.taggedEnum<Mark>();

const OutputIntent = Schema.Struct({
    S: Schema.String,
    OutputConditionIdentifier: Schema.optionalKey(Schema.String),
    OutputCondition: Schema.optionalKey(Schema.String),
    RegistryName: Schema.optionalKey(Schema.String),
    Info: Schema.optionalKey(Schema.String),
    DestOutputProfile: Schema.optionalKey(Schema.Struct({ N: Schema.Int })),
});

// --- [SERVICES] ------------------------------------------------------------------------

class PdfDocument extends Context.Service<PdfDocument>()('@rasm/pdf/document/PdfDocument', {
    make: Effect.gen(function* () {
        yield* Effect.promise(initNodeDecompression_parser);
        enableICC();
        return {
            open,
            inspect,
            clean,
            merge,
            split,
            rearrange,
            addPrinterMarks,
            fillForm: (bytes: Uint8Array, values: Record.ReadonlyRecord<string, FormFillValue>, options?: FillFormOptions) => Effect.try({ try: () => fillForm(bytes, values, options), catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative' }, 'PdfDocument.fillForm') }),
            flattenForm: (bytes: Uint8Array, options?: FlattenFormOptions) => Effect.try({ try: () => flattenForm(bytes, options), catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative' }, 'PdfDocument.flattenForm') }),
        };
    }),
}) {
    static readonly layer = Layer.effect(PdfDocument, PdfDocument.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mupdf = (operation: string) => PdfError.of({ _tag: 'Engine', engine: 'mupdf' }, operation);

const acquire = <Resource extends { destroy(): void } | null>(create: () => Resource, failure: (cause: unknown) => PdfError): Effect.Effect<Resource, PdfError, Scope.Scope> => Effect.acquireRelease(Effect.try({ try: create, catch: failure }), (resource) => Effect.sync(() => resource?.destroy()));

const openPdf = Effect.fnUntraced(function* (bytes: Uint8Array, password?: string) {
    const malformed = PdfError.of({ _tag: 'Malformed' }, 'PdfDocument.open');
    const document = yield* acquire(() => Document.openDocument(bytes, 'application/pdf'), malformed);
    return yield* Effect.fromNullishOr(document.asPDF()).pipe(
        Effect.mapError(() => malformed()),
        Effect.filterOrFail(
            (pdf) => !pdf.needsPassword() || (password !== undefined && pdf.authenticatePassword(password) !== 0),
            () => PdfError.of({ _tag: password === undefined ? 'PasswordRequired' : 'PasswordRejected' }, 'PdfDocument.open')(),
        ),
    );
});

const pageIndices = (document: PDFDocument) => Array.allocate(document.countPages()).keys().toArray();

const checkPage = (pageIndex: number, pageCount: number) => Schema.decodeEffect(Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: pageCount - 1 })))(pageIndex);

const withPage = <A, E>(document: PDFDocument, pageIndex: number, use: (page: PDFPage) => Effect.Effect<A, E, Scope.Scope>) =>
    checkPage(pageIndex, document.countPages()).pipe(
        Effect.flatMap((index) => acquire(() => document.loadPage(index), mupdf('PdfDocument.page'))),
        Effect.flatMap(use),
        Effect.scoped,
    );

const readEntries = (dictionary: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const entries: (readonly [string, PDFObject])[] = [];
    dictionary.forEach((value, key) => {
        entries.push([`${key}`, value]);
    });
    return entries;
};

const readOutline = (items: NonNullable<ReturnType<PDFDocument['loadOutline']>>): readonly OutlineItem[] => items.map((item) => ({ title: Option.fromUndefinedOr(item.title), uri: Option.fromUndefinedOr(item.uri), page: Option.fromUndefinedOr(item.page), open: item.open, children: readOutline(item.down ?? []) }));

const readBox = (object: PDFObject): Option.Option<Paper> => Schema.decodeUnknownOption(Paper.Bounds)(object.asJS({})).pipe(Option.map(Paper.fromBounds));

const readForms = (resources: PDFObject, forms: ReadonlyMap<number, PDFObject>): ReadonlyMap<number, PDFObject> =>
    readEntries(resources.get('XObject'))
        .filter(([, form]) => form.get('Subtype').asName() === 'Form')
        .reduce((found, [, form]) => (found.has(form.asIndirect()) ? found : readForms(form.get('Resources'), new Map(found).set(form.asIndirect(), form))), forms);

const readPaint = (rect: Rect, space: ColorSpace | null, alpha: number) => ({
    bounds: Option.liftPredicate(rect, (bounds) => Rect.isValid(bounds) && !Rect.isEmpty(bounds) && !Rect.isInfinite(bounds)).pipe(Option.map(Paper.fromBounds)),
    space: Option.fromNullishOr(space).pipe(
        Option.map((colorSpace) => ({
            name: colorSpace.getName(),
            type: colorSpace.getType(),
            spot: Option.liftPredicate(colorSpace.getName(), () => colorSpace.getType() === 'Separation' || colorSpace.isDeviceN()).pipe(Option.map((name) => SEPARATION_NAME.exec(name)?.groups?.['spot'] ?? name)),
            rgb: colorSpace.isRGB(),
            cmyk: colorSpace.isCMYK(),
            gray: colorSpace.isGray(),
        })),
    ),
    alpha,
});

const readImage = (source: Image, ctm: Matrix) => ({
    widthPixels: source.getWidth(),
    heightPixels: source.getHeight(),
    bitsPerComponent: source.getBitsPerComponent(),
    components: source.getNumberOfComponents(),
    imageMask: source.getImageMask(),
    dpiX: (source.getWidth() * 72) / Math.hypot(ctm[0], ctm[1]),
    dpiY: (source.getHeight() * 72) / Math.hypot(ctm[2], ctm[3]),
});

const readMetadata = (document: PDFDocument, bytes: Uint8Array, options: { readonly password?: string }) =>
    Effect.try({
        try: () => ({
            format: document.getMetaData(Document.META_FORMAT),
            pageCount: document.countPages(),
            info: Record.fromEntries(
                readEntries(document.getTrailer().get('Info'))
                    .filter(([, value]) => value.isString())
                    .map(([key, value]) => [key, value.asString()]),
            ),
            language: Option.fromNullishOr(document.getLanguage()),
            encryption: Option.fromUndefinedOr(document.getMetaData(Document.META_ENCRYPTION)).pipe(Option.filter((method) => method !== 'None')),
            repaired: document.wasRepaired(),
            permissions: Struct.keys(Document.PERMISSION).filter((permission) => document.hasPermission(permission)),
            embeddedFiles: Struct.keys(document.getEmbeddedFiles()),
            outputIntents: Array.getSomes(readEntries(document.getTrailer().get('Root', 'OutputIntents')).map(([, intent]) => Schema.decodeUnknownOption(OutputIntent)(intent.asJS({})))),
            signatures: Option.liftThrowable(listSignatures)(bytes).pipe(Option.getOrElse(() => [])),
            formFields: Option.liftThrowable(readFormFields)(bytes, options).pipe(Option.getOrElse(() => [])),
        }),
        catch: mupdf('PdfDocument.metadata'),
    });

const readPage = (page: PDFPage) =>
    Effect.try({
        try: () => {
            const object = page.getObject();
            const media = readBox(object.getInheritable('MediaBox')).pipe(Option.getOrElse(() => Paper.fromBounds(page.getBounds(Page.MEDIA_BOX))));
            const boxes = { media, crop: readBox(object.getInheritable('CropBox')), bleed: readBox(object.get('BleedBox')), trim: readBox(object.get('TrimBox')), art: readBox(object.get('ArtBox')) };
            const reference = Option.firstSomeOf([boxes.trim, boxes.crop]).pipe(Option.getOrElse(() => media));
            return {
                label: page.getLabel(),
                rotation: ((Math.trunc(object.getInheritable('Rotate').asNumber()) % 360) + 360) % 360,
                boxes,
                format: Array.head(find(reference.width, reference.height, { unit: 'pt', limit: 1 })).pipe(Option.filter(({ diffMm }) => diffMm <= 2)),
                annotations: page.getAnnotations().map((annotation) => ({
                    type: annotation.getType(),
                    bounds: Paper.fromBounds(annotation.getBounds()),
                    contents: Option.liftPredicate(annotation.getContents(), String.isNonEmpty),
                    author: Option.liftPredicate(annotation.getAuthor(), String.isNonEmpty),
                })),
            };
        },
        catch: mupdf('PdfDocument.page'),
    });

const readInventory = Effect.fnUntraced(function* (page: PDFPage, hairline: number) {
    const facts = yield* readPage(page);
    const root = page.getObject().getInheritable('Resources');
    const resources = [
        root,
        ...readForms(root, new Map())
            .values()
            .map((form) => form.get('Resources')),
    ];
    const states = resources.flatMap((dictionary) => readEntries(dictionary.get('ExtGState')).map(([, state]) => state));
    const marks: Mark[] = [];
    const stroke = yield* acquire(() => new StrokeState({ lineCap: 'Butt', lineJoin: 'Miter', lineWidth: 0, miterLimit: 10 }), mupdf('PdfDocument.inventory'));
    const device = yield* Effect.acquireRelease(
        Effect.try({
            try: () =>
                new Device({
                    fillPath: (...[path, , ctm, space, , alpha]) => {
                        marks.push(Mark.Paint({ ...readPaint(path.getBounds(stroke, ctm), space, alpha), width: Option.none() }));
                    },
                    strokePath: (...[path, state, ctm, space, , alpha]) => {
                        const scale = Math.sqrt(Math.abs(ctm[0] * ctm[3] - ctm[1] * ctm[2]));
                        marks.push(Mark.Paint({ ...readPaint(path.getBounds(state, ctm), space, alpha), width: Option.liftPredicate(state.getLineWidth() * scale, (width) => Number.Number.isFinite(width) && (state.getLineWidth() === 0 || scale > 0)) }));
                    },
                    fillText: (...[text, ctm, space, , alpha]) => {
                        marks.push(Mark.Paint({ ...readPaint(text.getBounds(stroke, ctm), space, alpha), width: Option.none() }));
                    },
                    strokeText: (...[text, state, ctm, space, , alpha]) => {
                        marks.push(Mark.Paint({ ...readPaint(text.getBounds(state, ctm), space, alpha), width: Option.none() }));
                    },
                    fillShade: (...[shade, , alpha]) => {
                        marks.push(Mark.Paint({ ...readPaint(shade.getBounds(), null, alpha), width: Option.none() }));
                    },
                    fillImage: (...[source, ctm, alpha]) => {
                        marks.push(Mark.Image({ ...readPaint(Rect.transform([0, 0, 1, 1], ctm), source.getColorSpace(), alpha), ...readImage(source, ctm) }));
                    },
                    fillImageMask: (...[source, ctm, space, , alpha]) => {
                        marks.push(Mark.Image({ ...readPaint(Rect.transform([0, 0, 1, 1], ctm), space, alpha), ...readImage(source, ctm) }));
                    },
                    beginGroup: (bounds, space, isolated, knockout, blend, alpha) => {
                        marks.push(Mark.Group({ ...readPaint(bounds, space, alpha), blend, isolated, knockout }));
                    },
                    beginMask: (...[, luminosity]) => {
                        marks.push(Mark.Mask({ luminosity }));
                    },
                }),
            catch: mupdf('PdfDocument.inventory'),
        }),
        (opened) =>
            Effect.sync(() => {
                opened.close();
                opened.destroy();
            }),
    );
    yield* Effect.try({ try: () => page.runPageContents(device, Matrix.identity), catch: mupdf('PdfDocument.inventory') });
    const paints = Array.filterMap(marks, Filter.tagged('Paint'));
    const images = Array.filterMap(marks, Filter.tagged('Image'));
    const groups = Array.filterMap(marks, Filter.tagged('Group'));
    const spaces = Array.getSomes([...paints, ...images, ...groups].map(({ space }) => space));
    const strokes = paints.flatMap(({ width, space, bounds }) =>
        width.pipe(
            Option.map((points) => ({ points, space, bounds })),
            Option.toArray,
        ),
    );
    const blendModes = Array.dedupe(groups.map(({ blend }) => blend).filter((blend) => blend !== 'Normal'));
    const softMask = marks.some(Mark.$is('Mask'));
    const painted = Array.getSomes([...paints, ...images].map(({ bounds }) => bounds));
    const fonts = resources.flatMap((dictionary) => readEntries(dictionary.get('Font'))).filter(([, font]) => font.isDictionary());
    const separations = resources.flatMap((dictionary) => readEntries(dictionary.get('ColorSpace'))).filter(([, space]) => ['Separation', 'DeviceN'].includes(space.get(0).asName()));
    return {
        ...facts,
        fonts: Array.dedupe(
            fonts.map(([resource, font]) => ({
                resource,
                baseFont: font.get('BaseFont').asName() || resource,
                subtype: font.get('Subtype').asName() || 'Unknown',
                embedded: font.get('Subtype').asName() === 'Type3' || FONT_FILES.some((file) => !font.get('FontDescriptor', file).isNull() || !font.get('DescendantFonts', 0, 'FontDescriptor', file).isNull()),
                subset: SUBSET_PREFIX.test(font.get('BaseFont').asName()),
                toUnicode: !font.get('ToUnicode').isNull(),
            })),
        ),
        images,
        colorSpaces: Array.dedupe(spaces.map(({ name }) => name)),
        spotColors: Array.dedupe([...separations.flatMap(([, space]) => [space.get(1), ...readEntries(space.get(1)).map(([, colorant]) => colorant)].map((colorant) => colorant.asName())).filter(String.isNonEmpty), ...spaces.flatMap(({ spot }) => Option.toArray(spot))]),
        deviceRgb: spaces.some(({ rgb }) => rgb),
        deviceCmyk: spaces.some(({ cmyk }) => cmyk),
        deviceGray: spaces.some(({ gray }) => gray),
        softMask,
        transparency: softMask || blendModes.length > 0 || [...paints, ...images, ...groups].some(({ alpha }) => alpha < 0.999),
        blendModes,
        overprint: states.some((state) => state.get('OP').asBoolean() || state.get('op').asBoolean()),
        overprintModes: Array.dedupe(
            states
                .map((state) => state.get('OPM'))
                .filter((mode) => mode.isNumber())
                .map((mode) => Math.trunc(mode.asNumber())),
        ),
        minStroke: Option.liftPredicate(
            strokes.map(({ points }) => points),
            Array.isArrayNonEmpty,
        ).pipe(Option.map(Array.min(Order.Number))),
        hairlines: strokes.filter(({ points }) => points < hairline),
        paintedBounds: Array.head(painted).pipe(Option.map((first) => painted.reduce((union, next) => union.union(next), first))),
    };
}, Effect.scoped);

const save = Effect.fnUntraced(function* (document: PDFDocument, { clean = true, compress = true, linearize = false, garbage = 3, subsetFonts = false }: SaveOptions = {}) {
    yield* Effect.when(Effect.try({ try: () => document.subsetFonts(), catch: mupdf('PdfDocument.save') }), Effect.succeed(subsetFonts));
    const buffer = yield* acquire(() => document.saveToBuffer([clean && 'clean', compress && 'compress', linearize && 'linearize', garbage > 0 && `garbage=${garbage}`].filter(Predicate.isString).join(',')), mupdf('PdfDocument.save'));
    return new Uint8Array(buffer.asUint8Array());
}, Effect.scoped);

const compose = Effect.fnUntraced(function* (parts: readonly (readonly [PDFDocument, readonly number[]])[], options: SaveOptions) {
    const output = yield* acquire(() => new PDFDocument(), mupdf('PdfDocument.compose'));
    yield* Effect.forEach(
        parts,
        Effect.fnUntraced(function* ([source, pages]) {
            yield* Effect.forEach(pages, (pageIndex) => checkPage(pageIndex, source.countPages()), { discard: true });
            const graft = yield* acquire(() => output.newGraftMap(), mupdf('PdfDocument.compose'));
            yield* Effect.try({
                try: () => {
                    pages.forEach((pageIndex) => {
                        graft.graftPage(-1, source, pageIndex);
                    });
                },
                catch: mupdf('PdfDocument.compose'),
            });
        }),
        { discard: true },
    );
    return yield* save(output, options);
}, Effect.scoped);

const markPage = Effect.fnUntraced(function* (document: PDFDocument, page: PDFPage, { bleed = Paper.convert(3, 'mm', 'pt'), registrationColour = false, ...marks }: NonNullable<Parameters<typeof Paper.printerMarks>[2]> & { readonly bleed?: number }) {
    const object = page.getObject();
    const { media, trim } = (yield* readPage(page)).boxes;
    const box = yield* trim.pipe(Option.match({ onNone: () => media.inset(bleed), onSome: Result.succeed }), Effect.fromResult);
    const operators = yield* Effect.fromResult(Paper.printerMarks(box, media, { ...marks, registrationColour }));
    const resources = object.getInheritable('Resources');
    const contents = object.get('Contents');
    yield* Effect.try({
        try: () => {
            page.setPageBox('TrimBox', box.bounds);
            object.put('Contents', [
                document.addStream('q\n', {}),
                ...[
                    contents,
                    ...Array.allocate(contents.length)
                        .keys()
                        .map((index) => contents.get(index)),
                ].filter((stream) => stream.isStream()),
                document.addStream(`\nQ\n${operators}\n`, {}),
            ]);
        },
        catch: mupdf('PdfDocument.addPrinterMarks'),
    });
    yield* Effect.when(
        Effect.try({
            try: () => {
                object.put('Resources', { ...Record.fromEntries(readEntries(resources)), ColorSpace: { ...Record.fromEntries(readEntries(resources.get('ColorSpace'))), CSReg: ['Separation', 'All', 'DeviceCMYK', { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [1, 1, 1, 1], N: 1 }] } });
            },
            catch: mupdf('PdfDocument.addPrinterMarks'),
        }),
        Effect.succeed(registrationColour && resources.get('ColorSpace', 'CSReg').isNull()),
    );
});

const open = Effect.fn('PdfDocument.open')(function* (bytes: Uint8Array, options: { readonly password?: string } = {}) {
    const document = yield* openPdf(bytes, options.password);
    return {
        pageCount: document.countPages(),
        metadata: readMetadata(document, bytes, options),
        outlines: Effect.try({ try: () => readOutline(document.loadOutline() ?? []), catch: mupdf('PdfDocument.outlines') }),
        embeddedFile: (name: string) =>
            acquire(
                () =>
                    Record.get(document.getEmbeddedFiles(), name).pipe(
                        Option.flatMapNullishOr((reference) => document.getEmbeddedFileContents(reference)),
                        Option.getOrNull,
                    ),
                mupdf('PdfDocument.embeddedFile'),
            ).pipe(
                Effect.map((contents) => Option.fromNullishOr(contents).pipe(Option.map((buffer) => new Uint8Array(buffer.asUint8Array())))),
                Effect.scoped,
            ),
        page: (pageIndex: number) => withPage(document, pageIndex, readPage),
        inventory: (pageIndex: number, hairline = 0.25) => withPage(document, pageIndex, (page) => readInventory(page, hairline)),
        text: (pageIndex: number) => withPage(document, pageIndex, (page) => acquire(() => page.toStructuredText(''), mupdf('PdfDocument.text')).pipe(Effect.map((structured) => structured.asText()))),
        search: (pageIndex: number, needle: string) => withPage(document, pageIndex, (page) => Effect.try({ try: () => page.search(needle, undefined), catch: mupdf('PdfDocument.search') })),
        render: (
            pageIndex: number,
            { dpi = 150, colorspace = 'rgb', box = 'CropBox', alpha = false, format = 'png', quality = 90 }: { readonly dpi?: number; readonly colorspace?: keyof typeof COLOR_SPACES; readonly box?: PageBox; readonly alpha?: boolean; readonly format?: keyof typeof ENCODINGS; readonly quality?: number } = {},
        ) =>
            Effect.fromResult(Paper.resolution(dpi)).pipe(
                Effect.andThen(
                    withPage(document, pageIndex, (page) =>
                        acquire(() => page.toPixmap(Matrix.scale(dpi / 72, dpi / 72), COLOR_SPACES[colorspace], alpha, true, undefined, box), mupdf('PdfDocument.render')).pipe(
                            Effect.flatMap((pixmap) => Effect.try({ try: () => ({ width: pixmap.getWidth(), height: pixmap.getHeight(), components: pixmap.getNumberOfComponents(), alpha: pixmap.getAlpha() !== 0, data: new Uint8Array(ENCODINGS[format](pixmap, quality)) }), catch: mupdf('PdfDocument.render') })),
                        ),
                    ),
                ),
            ),
        setPageBox: (pageIndex: number, box: PageBox, rect: Paper) => withPage(document, pageIndex, (page) => Effect.try({ try: () => page.setPageBox(box, rect.bounds), catch: mupdf('PdfDocument.setPageBox') })),
        setPageLabels: (...labels: Parameters<PDFDocument['setPageLabels']>) => Effect.try({ try: () => document.setPageLabels(...labels), catch: mupdf('PdfDocument.setPageLabels') }),
        setMetadata: (entries: Record.ReadonlyRecord<string, string>) =>
            Effect.try({
                try: () => {
                    Record.toEntries(entries).forEach(([key, value]) => {
                        document.setMetaData(key, value);
                    });
                },
                catch: mupdf('PdfDocument.setMetadata'),
            }),
        bake: (...targets: Parameters<PDFDocument['bake']>) => Effect.try({ try: () => document.bake(...targets), catch: mupdf('PdfDocument.bake') }),
        save: (saveOptions?: SaveOptions) => save(document, saveOptions),
    };
});

const inspect = Effect.fn('PdfDocument.inspect')(function* (bytes: Uint8Array, { hairline = 0.25, ...options }: { readonly password?: string; readonly hairline?: number } = {}) {
    const document = yield* openPdf(bytes, options.password);
    const metadata = yield* readMetadata(document, bytes, options);
    const pages = yield* Effect.forEach(pageIndices(document), (pageIndex) => withPage(document, pageIndex, (page) => readInventory(page, hairline)));
    return { metadata, pages: pages.map((page, pageIndex) => ({ pageIndex, ...page })) };
}, Effect.scoped);

const clean = Effect.fn('PdfDocument.clean')(function* (bytes: Uint8Array, { password, ...options }: SaveOptions & { readonly password?: string } = {}) {
    return yield* save(yield* openPdf(bytes, password), options);
}, Effect.scoped);

const merge = Effect.fn('PdfDocument.merge')(function* (sources: Array.NonEmptyReadonlyArray<{ readonly bytes: Uint8Array; readonly password?: string }>, { password, ...options }: SaveOptions & { readonly password?: string } = {}) {
    const documents = yield* Effect.forEach(sources, (source) => openPdf(source.bytes, source.password ?? password));
    return yield* compose(
        documents.map((document) => [document, pageIndices(document)]),
        options,
    );
}, Effect.scoped);

const split = Effect.fn('PdfDocument.split')(function* (bytes: Uint8Array, groups: Array.NonEmptyReadonlyArray<Array.NonEmptyReadonlyArray<number>>, { password, ...options }: SaveOptions & { readonly password?: string } = {}) {
    const document = yield* openPdf(bytes, password);
    return yield* Effect.forEach(groups, (pages) => compose([[document, pages]], options));
}, Effect.scoped);

const rearrange = Effect.fn('PdfDocument.rearrange')(function* (bytes: Uint8Array, pages: Array.NonEmptyReadonlyArray<number>, { password, ...options }: SaveOptions & { readonly password?: string } = {}) {
    const document = yield* openPdf(bytes, password);
    yield* Effect.forEach(pages, (pageIndex) => checkPage(pageIndex, document.countPages()), { discard: true });
    yield* Effect.try({ try: () => document.rearrangePages([...pages]), catch: mupdf('PdfDocument.rearrange') });
    return yield* save(document, options);
}, Effect.scoped);

const addPrinterMarks = Effect.fn('PdfDocument.addPrinterMarks')(function* (bytes: Uint8Array, { password, ...options }: Parameters<typeof markPage>[2] & { readonly password?: string } = {}) {
    const document = yield* openPdf(bytes, password);
    yield* Effect.forEach(pageIndices(document), (pageIndex) => withPage(document, pageIndex, (page) => markPage(document, page, options)), { discard: true });
    return yield* save(document);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfDocument };
