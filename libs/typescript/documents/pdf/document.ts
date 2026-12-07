import { Array, Boolean, Context, Effect, Layer, Match, Option, Schema, type Scope, Struct } from 'effect';
import { type BlendMode, type Buffer, ColorSpace, Device, Document, type DocumentPermission, type Image, Matrix, Page, type Path, PDFDocument, type PDFGraftMap, type PDFObject, type PDFPage, type Pixmap, Rect, type Shade, StrokeState, type StructuredText, type Text } from 'mupdf';
import { listSignatures, readFormFields } from 'pdfnative';
import { PdfError } from '#/error';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type RenderColorSpace = 'rgb' | 'cmyk' | 'gray';
type RenderFormat = 'png' | 'jpeg' | 'raw';
type PageBoxKind = 'MediaBox' | 'CropBox' | 'BleedBox' | 'TrimBox' | 'ArtBox';
type PaperRectValue = PageGeometry['boxes']['media'];

interface RawOutlineItem {
    readonly title?: string | undefined;
    readonly uri?: string | undefined;
    readonly open: boolean;
    readonly page?: number;
    readonly down?: readonly RawOutlineItem[];
}

interface MuPdfDeviceCallbacks {
    readonly fillPath?: (path: Path, evenOdd: boolean, ctm: Matrix, colorspace: ColorSpace, color: number[], alpha: number) => void;
    readonly strokePath?: (path: Path, stroke: StrokeState, ctm: Matrix, colorspace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillText?: (text: Text, ctm: Matrix, colorspace: ColorSpace, color: number[], alpha: number) => void;
    readonly strokeText?: (text: Text, stroke: StrokeState, ctm: Matrix, colorspace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillImage?: (image: Image, ctm: Matrix, alpha: number) => void;
    readonly fillImageMask?: (image: Image, ctm: Matrix, colorspace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillShade?: (shade: Shade, ctm: Matrix, alpha: number) => void;
    readonly beginMask?: (bbox: Rect, luminosity: boolean, colorspace: ColorSpace, color: number[]) => void;
    readonly beginGroup?: (bbox: Rect, colorspace: ColorSpace, isolated: boolean, knockout: boolean, blendmode: BlendMode, alpha: number) => void;
}

interface OutlineNode {
    readonly title: string;
    readonly page: Option.Option<number>;
    readonly uri: Option.Option<string>;
    readonly open: boolean;
    readonly children: readonly OutlineNode[];
}

interface RenderOptions {
    readonly dpi?: number;
    readonly colorspace?: RenderColorSpace;
    readonly box?: PageBoxKind;
    readonly alpha?: boolean;
    readonly format?: RenderFormat;
    readonly jpegQuality?: number;
}

interface SaveOptions {
    readonly clean?: boolean;
    readonly garbage?: 0 | 1 | 2 | 3 | 4;
    readonly compress?: boolean;
    readonly linearize?: boolean;
    readonly subsetFonts?: boolean;
}

interface MergeSource {
    readonly bytes: Uint8Array;
    readonly password?: string;
}

interface PageRangeInput {
    readonly start: number;
    readonly end?: number;
}

interface PrinterMarksOptions {
    readonly password?: string;
    readonly bleedPt?: number;
    readonly crop?: boolean;
    readonly registration?: boolean;
    readonly colourBars?: boolean | { readonly tints?: boolean; readonly sizePt?: number };
    readonly registrationColour?: boolean;
    readonly artifact?: boolean;
}

interface PdfHandle {
    readonly pageCount: number;
    readonly metadata: Effect.Effect<DocumentMetadata, PdfError>;
    readonly outlines: Effect.Effect<readonly OutlineNode[], PdfError>;
    readonly boxes: (pageIndex: number) => Effect.Effect<PageGeometry, PdfError>;
    readonly inventory: (pageIndex: number, hairlineThresholdPt?: number) => Effect.Effect<PageInventory, PdfError>;
    readonly text: (pageIndex: number) => Effect.Effect<string, PdfError>;
    readonly render: (pageIndex: number, options?: RenderOptions) => Effect.Effect<RenderedPage, PdfError>;
    readonly setPageBox: (pageIndex: number, box: PageBoxKind, rect: PaperRectValue) => Effect.Effect<void, PdfError>;
    readonly save: (options?: SaveOptions) => Effect.Effect<Uint8Array, PdfError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBSET_PREFIX_PATTERN = /^[A-Z]{6}\+/u;
const MUPDF_SEPARATION_PATTERN = /^Separation\([^,]+,(?<spot>[^)]+)\)$/u;
const DEFAULT_HAIRLINE_PT = 0.25;
const DEFAULT_RENDER_DPI = 150;
const DEFAULT_JPEG_QUALITY = 90;

const PERMISSION_KEYS: readonly DocumentPermission[] = ['print', 'copy', 'edit', 'annotate', 'form', 'accessibility', 'assemble', 'print-hq'];

const RENDER_COLOR_SPACES = {
    rgb: () => ColorSpace.DeviceRGB,
    cmyk: () => ColorSpace.DeviceCMYK,
    gray: () => ColorSpace.DeviceGray,
} as const satisfies Record<RenderColorSpace, () => ColorSpace>;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const NonNegativeFinite = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const OptionalString = Schema.OptionFromUndefinedOr(Schema.String);

class OutputIntentInfo extends Schema.Opaque<OutputIntentInfo>()(
    Schema.Struct({
        subtype: Schema.String,
        outputConditionIdentifier: OptionalString,
        outputCondition: OptionalString,
        info: OptionalString,
        registryName: OptionalString,
        hasDestProfile: Schema.Boolean,
        profileComponents: Schema.OptionFromUndefinedOr(Schema.Int),
    }),
) {}

class SignatureSummary extends Schema.Opaque<SignatureSummary>()(
    Schema.Struct({
        fieldName: OptionalString,
        subFilter: Schema.String,
        isDocTimestamp: Schema.Boolean,
        isPlaceholder: Schema.Boolean,
        byteRangeLength: NonNegativeInt,
    }),
) {}

class FormFieldSummary extends Schema.Opaque<FormFieldSummary>()(
    Schema.Struct({
        name: Schema.String,
        fieldType: Schema.String,
        readOnly: Schema.Boolean,
        required: Schema.Boolean,
    }),
) {}

class DocumentMetadata extends Schema.Opaque<DocumentMetadata>()(
    Schema.Struct({
        version: Schema.String,
        pageCount: NonNegativeInt,
        title: OptionalString,
        author: OptionalString,
        subject: OptionalString,
        keywords: OptionalString,
        creator: OptionalString,
        producer: OptionalString,
        creationDate: OptionalString,
        modificationDate: OptionalString,
        language: OptionalString,
        trapped: OptionalString,
        encrypted: Schema.Boolean,
        repaired: Schema.Boolean,
        permissions: Schema.Array(Schema.String),
        embeddedFiles: Schema.Array(Schema.String),
        outputIntents: Schema.Array(OutputIntentInfo),
        signatures: Schema.Array(SignatureSummary),
        formFields: Schema.Array(FormFieldSummary),
    }),
) {}

class PageGeometry extends Schema.Opaque<PageGeometry>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        label: Schema.String,
        rotation: Schema.Int,
        boxes: Paper.PageBoxes,
        matchedFormat: OptionalString,
        matchedRotated: Schema.Boolean,
    }),
) {}

class FontInfo extends Schema.Opaque<FontInfo>()(
    Schema.Struct({
        resourceName: Schema.String,
        baseFont: Schema.String,
        subtype: Schema.String,
        embedded: Schema.Boolean,
        subset: Schema.Boolean,
        hasToUnicode: Schema.Boolean,
    }),
) {}

class ImageInfo extends Schema.Opaque<ImageInfo>()(
    Schema.Struct({
        widthPx: NonNegativeInt,
        heightPx: NonNegativeInt,
        bitsPerComponent: NonNegativeInt,
        components: NonNegativeInt,
        colorSpace: Schema.String,
        colorSpaceType: Schema.String,
        effectiveDpiX: NonNegativeFinite,
        effectiveDpiY: NonNegativeFinite,
        imageMask: Schema.Boolean,
        bounds: Paper.Rect,
    }),
) {}

class HairlineInfo extends Schema.Opaque<HairlineInfo>()(
    Schema.Struct({
        widthPt: NonNegativeFinite,
        colorSpace: Schema.String,
        bounds: Paper.Rect,
    }),
) {}

class PageInventory extends Schema.Opaque<PageInventory>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        fonts: Schema.Array(FontInfo),
        images: Schema.Array(ImageInfo),
        colorSpaces: Schema.Array(Schema.String),
        spotColors: Schema.Array(Schema.String),
        hasDeviceRgb: Schema.Boolean,
        hasDeviceCmyk: Schema.Boolean,
        hasDeviceGray: Schema.Boolean,
        hasTransparency: Schema.Boolean,
        hasSoftMask: Schema.Boolean,
        blendModes: Schema.Array(Schema.String),
        minStrokePt: Schema.OptionFromUndefinedOr(NonNegativeFinite),
        hairlines: Schema.Array(HairlineInfo),
        paintedBounds: Schema.OptionFromUndefinedOr(Paper.Rect),
    }),
) {}

class RenderedPage extends Schema.Opaque<RenderedPage>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        width: NonNegativeInt,
        height: NonNegativeInt,
        dpi: NonNegativeFinite,
        colorspace: Schema.Literals(['rgb', 'cmyk', 'gray']),
        format: Schema.Literals(['png', 'jpeg', 'raw']),
        components: NonNegativeInt,
        hasAlpha: Schema.Boolean,
        data: Schema.Uint8Array,
    }),
) {}

class DocumentInspection extends Schema.Opaque<DocumentInspection>()(
    Schema.Struct({
        metadata: DocumentMetadata,
        pages: Schema.Array(PageGeometry),
        inventories: Schema.Array(PageInventory),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class PdfDocument extends Context.Service<PdfDocument>()('@rasm/pdf/document/PdfDocument', {
    make: Effect.succeed({
        open: (bytes: Uint8Array, options?: { readonly password?: string }): Effect.Effect<PdfHandle, PdfError, Scope.Scope> => openHandle(bytes, options),
        inspect: (bytes: Uint8Array, options?: { readonly password?: string; readonly hairlineThresholdPt?: number }): Effect.Effect<DocumentInspection, PdfError> => inspectDocument(bytes, options),
        clean: (bytes: Uint8Array, options?: SaveOptions & { readonly password?: string }): Effect.Effect<Uint8Array, PdfError> => cleanDocument(bytes, options),
        merge: (sources: readonly MergeSource[], options?: SaveOptions & { readonly password?: string }): Effect.Effect<Uint8Array, PdfError> => mergeDocuments(sources, options),
        split: (bytes: Uint8Array, ranges: readonly PageRangeInput[], options?: SaveOptions & { readonly password?: string }): Effect.Effect<readonly Uint8Array[], PdfError> => splitDocument(bytes, ranges, options),
        extract: (bytes: Uint8Array, pageIndices: readonly number[], options?: SaveOptions & { readonly password?: string }): Effect.Effect<Uint8Array, PdfError> => extractDocumentPages(bytes, pageIndices, options),
        addPrinterMarks: (bytes: Uint8Array, options?: PrinterMarksOptions): Effect.Effect<Uint8Array, PdfError> => applyPrinterMarks(bytes, options),
    } as const),
}) {
    // --- [SCHEMAS]

    static readonly OutputIntentInfo = OutputIntentInfo;
    static readonly SignatureSummary = SignatureSummary;
    static readonly FormFieldSummary = FormFieldSummary;
    static readonly Metadata = DocumentMetadata;
    static readonly PageGeometry = PageGeometry;
    static readonly FontInfo = FontInfo;
    static readonly ImageInfo = ImageInfo;
    static readonly HairlineInfo = HairlineInfo;
    static readonly PageInventory = PageInventory;
    static readonly RenderedPage = RenderedPage;
    static readonly DocumentInspection = DocumentInspection;

    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfDocument, PdfDocument.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const destroyQuietly = (resource: { destroy(): void }): Effect.Effect<void> =>
    Effect.sync(() => {
        resource.destroy();
    });

const acquirePdfDoc = (bytes: Uint8Array, password?: string): Effect.Effect<PDFDocument, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => Document.openDocument(bytes, 'application/pdf'),
            catch: PdfError.of({ _tag: 'Malformed', detail: 'failed to open PDF document' }, 'PdfDocument.open'),
        }).pipe(
            Effect.flatMap((doc) =>
                Option.match(Option.fromNullishOr(doc.asPDF()), {
                    onNone: () => destroyQuietly(doc).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Malformed', detail: 'input bytes are not a valid PDF document' }, 'PdfDocument.open')()))),
                    onSome: (pdfDoc) => authenticatePdfDoc(pdfDoc, password),
                }),
            ),
        ),
        destroyQuietly,
    );

const authenticatePdfDoc = (pdfDoc: PDFDocument, password?: string): Effect.Effect<PDFDocument, PdfError> =>
    Boolean.match(pdfDoc.needsPassword(), {
        onFalse: () => Effect.succeed(pdfDoc),
        onTrue: () =>
            Option.match(Option.fromUndefinedOr(password), {
                onNone: () => destroyQuietly(pdfDoc).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Encrypted', detail: 'document requires a password' }, 'PdfDocument.open')()))),
                onSome: (secret) =>
                    Boolean.match(pdfDoc.authenticatePassword(secret) !== 0, {
                        onTrue: () => Effect.succeed(pdfDoc),
                        onFalse: () => destroyQuietly(pdfDoc).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Encrypted', detail: 'invalid document password' }, 'PdfDocument.open')()))),
                    }),
            }),
    });

const acquirePage = (doc: PDFDocument, pageIndex: number, operation: string): Effect.Effect<PDFPage, PdfError, Scope.Scope> => {
    const pageCount = doc.countPages();
    return Boolean.match(Number.isInteger(pageIndex) && pageIndex >= 0 && pageIndex < pageCount, {
        onFalse: () => Effect.fail(PdfError.of({ _tag: 'PageOutOfRange', page: pageIndex, pageCount }, operation)()),
        onTrue: () =>
            Effect.acquireRelease(
                Effect.try({
                    try: () => doc.loadPage(pageIndex),
                    catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to load page ${pageIndex}` }, operation),
                }),
                destroyQuietly,
            ),
    });
};

const acquireBuffer = (create: () => Buffer, operation: string): Effect.Effect<Buffer, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: create,
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate MuPDF buffer' }, operation),
        }),
        destroyQuietly,
    );

const acquirePixmap = (create: () => Pixmap, operation: string): Effect.Effect<Pixmap, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: create,
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to render MuPDF pixmap' }, operation),
        }),
        destroyQuietly,
    );

const acquireStructuredText = (page: PDFPage): Effect.Effect<StructuredText, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => page.toStructuredText(''),
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to extract structured text' }, 'PdfDocument.text'),
        }),
        destroyQuietly,
    );

const acquireStrokeState = (): Effect.Effect<StrokeState, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => new StrokeState({ lineCap: 'Butt', lineJoin: 'Miter', lineWidth: 0, miterLimit: 10 }),
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate MuPDF stroke state' }, 'PdfDocument.inventory'),
        }),
        destroyQuietly,
    );

const acquireDevice = (callbacks: MuPdfDeviceCallbacks): Effect.Effect<Device, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => new Device(callbacks),
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate MuPDF inspection device' }, 'PdfDocument.inventory'),
        }),
        (device) =>
            Effect.sync(() => {
                device.close();
                device.destroy();
            }),
    );

const nonEmptyOption = (value: string | null | undefined): Option.Option<string> =>
    Option.fromNullishOr(value).pipe(
        Option.map((text) => text.trim()),
        Option.filter((text) => text.length > 0),
    );

const readPdfString = (obj: PDFObject): Option.Option<string> =>
    Boolean.match(!obj.isNull() && (obj.isString() || obj.isName()), {
        onFalse: () => Option.none(),
        onTrue: () => nonEmptyOption(Boolean.match(obj.isName(), { onTrue: () => obj.asName(), onFalse: () => obj.asString() })),
    });

const readPdfRect = (obj: PDFObject): Option.Option<PaperRectValue> =>
    Boolean.match(!obj.isNull() && obj.isArray() && obj.length === 4, {
        onFalse: () => Option.none(),
        onTrue: () => {
            const values = Array.makeBy(4, (idx) => obj.get(idx).asNumber());
            const [x0, y0 = 0, x1 = 0, y1 = 0] = values;
            return Boolean.match(values.every(Number.isFinite), {
                onFalse: () => Option.none(),
                onTrue: () => Option.some(Paper.rect(x0, y0, x1, y1)),
            });
        },
    });

const readOutputIntents = (doc: PDFDocument): readonly OutputIntentInfo[] => {
    const intents = doc.getTrailer().get('Root', 'OutputIntents');
    return Boolean.match(!intents.isNull() && intents.isArray(), {
        onFalse: () => [],
        onTrue: () =>
            Array.makeBy(intents.length, (idx) => intents.get(idx))
                .filter((entry) => !entry.isNull() && entry.isDictionary())
                .map((entry) => {
                    const destProfile = entry.get('DestOutputProfile');
                    const hasDestProfile = !destProfile.isNull() && destProfile.isStream();
                    const nObj = destProfile.get('N');
                    const profileComponents = Boolean.match(hasDestProfile && nObj.isNumber(), {
                        onTrue: () => Option.some(Math.trunc(nObj.asNumber())),
                        onFalse: () => Option.none(),
                    });
                    return OutputIntentInfo.make({
                        subtype: Option.getOrElse(readPdfString(entry.get('S')), () => 'Unknown'),
                        outputConditionIdentifier: readPdfString(entry.get('OutputConditionIdentifier')),
                        outputCondition: readPdfString(entry.get('OutputCondition')),
                        info: readPdfString(entry.get('Info')),
                        registryName: readPdfString(entry.get('RegistryName')),
                        hasDestProfile,
                        profileComponents,
                    });
                }),
    });
};

const readSignaturesSafe = (bytes: Uint8Array): readonly SignatureSummary[] =>
    Option.getOrElse(
        Option.liftThrowable(() => listSignatures(bytes))().pipe(
            Option.map((entries) =>
                entries.map((entry) =>
                    SignatureSummary.make({
                        fieldName: nonEmptyOption(entry.fieldName),
                        subFilter: entry.subFilter,
                        isDocTimestamp: entry.isDocTimestamp,
                        isPlaceholder: entry.isPlaceholder,
                        byteRangeLength: entry.byteRange.length,
                    }),
                ),
            ),
        ),
        () => [],
    );

const readFormFieldsSafe = (bytes: Uint8Array, password?: string): readonly FormFieldSummary[] =>
    Option.getOrElse(
        Option.liftThrowable(() => readFormFields(bytes, password === undefined ? undefined : { password }))().pipe(
            Option.map((fields) =>
                fields.map((field) =>
                    FormFieldSummary.make({
                        name: field.name,
                        fieldType: field.type,
                        readOnly: field.readOnly,
                        required: field.required,
                    }),
                ),
            ),
        ),
        () => [],
    );

const readMetadata = (doc: PDFDocument, sourceBytes: Uint8Array, password?: string): Effect.Effect<DocumentMetadata, PdfError> =>
    Effect.try({
        try: () => {
            const rawVersion = doc.getVersion();
            const version = `${Math.floor(rawVersion / 10)}.${rawVersion % 10}`;
            const trapped = readPdfString(doc.getTrailer().get('Info', 'Trapped'));
            const embeddedFiles = Struct.keys(doc.getEmbeddedFiles());
            return DocumentMetadata.make({
                version,
                pageCount: doc.countPages(),
                title: nonEmptyOption(doc.getMetaData(Document.META_INFO_TITLE)),
                author: nonEmptyOption(doc.getMetaData(Document.META_INFO_AUTHOR)),
                subject: nonEmptyOption(doc.getMetaData(Document.META_INFO_SUBJECT)),
                keywords: nonEmptyOption(doc.getMetaData(Document.META_INFO_KEYWORDS)),
                creator: nonEmptyOption(doc.getMetaData(Document.META_INFO_CREATOR)),
                producer: nonEmptyOption(doc.getMetaData(Document.META_INFO_PRODUCER)),
                creationDate: nonEmptyOption(doc.getMetaData(Document.META_INFO_CREATIONDATE)),
                modificationDate: nonEmptyOption(doc.getMetaData(Document.META_INFO_MODIFICATIONDATE)),
                language: nonEmptyOption(doc.getLanguage()),
                trapped,
                encrypted: nonEmptyOption(doc.getMetaData(Document.META_ENCRYPTION)).pipe(
                    Option.map((enc) => enc !== 'None'),
                    Option.getOrElse(() => false),
                ),
                repaired: doc.wasRepaired(),
                permissions: PERMISSION_KEYS.filter((perm) => doc.hasPermission(perm)),
                embeddedFiles,
                outputIntents: readOutputIntents(doc),
                signatures: readSignaturesSafe(sourceBytes),
                formFields: readFormFieldsSafe(sourceBytes, password),
            });
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to read document metadata' }, 'PdfDocument.metadata'),
    });

const mapOutlineItems = (items: readonly RawOutlineItem[]): readonly OutlineNode[] =>
    items.map((item) => ({
        title: item.title ?? '',
        page: Option.fromUndefinedOr(item.page),
        uri: nonEmptyOption(item.uri),
        open: item.open,
        children: Option.match(Option.fromUndefinedOr(item.down), {
            onNone: () => [],
            onSome: (children) => mapOutlineItems(children),
        }),
    }));

const readOutlines = (doc: PDFDocument): Effect.Effect<readonly OutlineNode[], PdfError> =>
    Effect.try({
        try: () =>
            Option.match(Option.fromNullishOr(doc.loadOutline()), {
                onNone: () => [],
                onSome: (items) => mapOutlineItems(items),
            }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to read document outlines' }, 'PdfDocument.outlines'),
    });

const readPageBoxes = (doc: PDFDocument, pageIndex: number): Effect.Effect<PageGeometry, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.boxes');
            const obj = page.getObject();
            const fallbackBounds = page.getBounds(Page.MEDIA_BOX);
            const fallbackRect = Paper.rect(fallbackBounds[0], fallbackBounds[1], fallbackBounds[2], fallbackBounds[3]);
            const media = Option.getOrElse(readPdfRect(obj.getInheritable('MediaBox')), () => fallbackRect);
            const crop = readPdfRect(obj.getInheritable('CropBox'));
            const bleed = readPdfRect(obj.get('BleedBox'));
            const trim = readPdfRect(obj.get('TrimBox'));
            const art = readPdfRect(obj.get('ArtBox'));
            const rotObj = obj.getInheritable('Rotate');
            const rotation = Boolean.match(!rotObj.isNull() && rotObj.isNumber(), {
                onTrue: () => ((Math.trunc(rotObj.asNumber()) % 360) + 360) % 360,
                onFalse: () => 0,
            });
            const referenceRect = Option.getOrElse(trim, () => Option.getOrElse(crop, () => media));
            const closest = Array.head(Paper.matchSize(Paper.rectWidth(referenceRect), Paper.rectHeight(referenceRect), { unit: 'pt', limit: 1 })).pipe(Option.filter((entry) => entry.diffMm <= 2));
            return PageGeometry.make({
                pageIndex,
                label: page.getLabel(),
                rotation,
                boxes: Paper.PageBoxes.make({ media, crop, bleed, trim, art }),
                matchedFormat: closest.pipe(Option.map((entry) => entry.paper.name)),
                matchedRotated: closest.pipe(
                    Option.map((entry) => entry.rotated),
                    Option.getOrElse(() => false),
                ),
            });
        }),
    );

const hasEmbeddedFontStream = (descriptor: PDFObject): boolean => !descriptor.isNull() && descriptor.isDictionary() && (!descriptor.get('FontFile').isNull() || !descriptor.get('FontFile2').isNull() || !descriptor.get('FontFile3').isNull());

const isFontEmbedded = (fontObj: PDFObject, subtype: string): boolean =>
    Match.value(subtype).pipe(
        Match.when('Type3', () => true),
        Match.when('Type0', () => {
            const descendants = fontObj.get('DescendantFonts');
            return Boolean.match(!descendants.isNull() && descendants.isArray() && descendants.length > 0, {
                onFalse: () => false,
                onTrue: () => hasEmbeddedFontStream(descendants.get(0).get('FontDescriptor')),
            });
        }),
        Match.orElse(() => hasEmbeddedFontStream(fontObj.get('FontDescriptor'))),
    );

const collectResourceFonts = (pageObj: PDFObject): readonly FontInfo[] => {
    const fontsDict = pageObj.getInheritable('Resources').get('Font');
    const collected: FontInfo[] = [];
    Boolean.match(!fontsDict.isNull() && fontsDict.isDictionary(), {
        onFalse: () => undefined,
        onTrue: () => {
            fontsDict.forEach((fontObj, key) => {
                Boolean.match(!fontObj.isNull() && fontObj.isDictionary(), {
                    onFalse: () => undefined,
                    onTrue: () => {
                        const baseFont = Option.getOrElse(readPdfString(fontObj.get('BaseFont')), () => `${key}`);
                        const subtype = Option.getOrElse(readPdfString(fontObj.get('Subtype')), () => 'Unknown');
                        collected.push(
                            FontInfo.make({
                                resourceName: `${key}`,
                                baseFont,
                                subtype,
                                embedded: isFontEmbedded(fontObj, subtype),
                                subset: SUBSET_PREFIX_PATTERN.test(baseFont),
                                hasToUnicode: !fontObj.get('ToUnicode').isNull(),
                            }),
                        );
                    },
                });
            });
        },
    });
    return collected;
};

const collectResourceSpots = (pageObj: PDFObject): readonly string[] => {
    const csDict = pageObj.getInheritable('Resources').get('ColorSpace');
    const spots: string[] = [];
    Boolean.match(!csDict.isNull() && csDict.isDictionary(), {
        onFalse: () => undefined,
        onTrue: () => {
            csDict.forEach((csObj) => {
                const resolved = csObj.resolve();
                Boolean.match(!resolved.isNull() && resolved.isArray() && resolved.length >= 2, {
                    onFalse: () => undefined,
                    onTrue: () => {
                        const kind = Option.getOrElse(readPdfString(resolved.get(0)), () => '');
                        Match.value(kind).pipe(
                            Match.when('Separation', () => {
                                Option.match(readPdfString(resolved.get(1)), {
                                    onNone: () => undefined,
                                    onSome: (name) => {
                                        spots.push(name);
                                    },
                                });
                            }),
                            Match.when('DeviceN', () => {
                                const names = resolved.get(1);
                                Boolean.match(!names.isNull() && names.isArray(), {
                                    onFalse: () => undefined,
                                    onTrue: () => {
                                        Array.getSomes(Array.makeBy(names.length, (idx) => readPdfString(names.get(idx)))).forEach((name) => {
                                            spots.push(name);
                                        });
                                    },
                                });
                            }),
                            Match.orElse(() => undefined),
                        );
                    },
                });
            });
        },
    });
    return Array.dedupe(spots);
};

const unionRects = (rects: readonly PaperRectValue[]): Option.Option<PaperRectValue> => Array.head(rects).pipe(Option.map((first) => Array.reduce(rects, first, (acc, next) => Paper.rect(Math.min(acc.x0, next.x0), Math.min(acc.y0, next.y0), Math.max(acc.x1, next.x1), Math.max(acc.y1, next.y1)))));

const createPaintCollector = (resourceSpots: readonly string[], hairlineThresholdPt: number) => {
    const images: ImageInfo[] = [];
    const colorSpaces = new Set<string>();
    const spotColors = new Set<string>(resourceSpots);
    const blendModes = new Set<string>();
    const hairlines: HairlineInfo[] = [];
    const bounds: PaperRectValue[] = [];
    const flags = {
        hasTransparency: false,
        hasSoftMask: false,
        hasDeviceRgb: false,
        hasDeviceCmyk: false,
        hasDeviceGray: false,
        minStrokePt: Number.POSITIVE_INFINITY,
    };

    const recordColorSpace = (cs: ColorSpace | null): string =>
        Option.match(Option.fromNullishOr(cs), {
            onNone: () => 'None',
            onSome: (space) => {
                const name = space.getName();
                const csType = space.getType();
                colorSpaces.add(name);
                Boolean.match(space.isRGB(), {
                    onTrue: () => {
                        flags.hasDeviceRgb = true;
                    },
                    onFalse: () => undefined,
                });
                Boolean.match(space.isCMYK(), {
                    onTrue: () => {
                        flags.hasDeviceCmyk = true;
                    },
                    onFalse: () => undefined,
                });
                Boolean.match(space.isGray(), {
                    onTrue: () => {
                        flags.hasDeviceGray = true;
                    },
                    onFalse: () => undefined,
                });
                Boolean.match(csType === 'Separation' || space.isDeviceN(), {
                    onTrue: () => {
                        const extracted = MUPDF_SEPARATION_PATTERN.exec(name)?.groups?.['spot'];
                        spotColors.add(extracted ?? name);
                    },
                    onFalse: () => undefined,
                });
                return name;
            },
        });

    const recordAlpha = (alpha: number): void => {
        Boolean.match(alpha < 0.999, {
            onTrue: () => {
                flags.hasTransparency = true;
            },
            onFalse: () => undefined,
        });
    };

    const recordRect = (rect: Rect): void => {
        Boolean.match(Rect.isValid(rect) && !Rect.isEmpty(rect) && !Rect.isInfinite(rect), {
            onTrue: () => {
                bounds.push(Paper.rect(rect[0], rect[1], rect[2], rect[3]));
            },
            onFalse: () => undefined,
        });
    };

    const recordStroke = (path: Path, stroke: StrokeState, ctm: Matrix, cs: ColorSpace, alpha: number): void => {
        const csName = recordColorSpace(cs);
        recordAlpha(alpha);
        const rect = path.getBounds(stroke, ctm);
        recordRect(rect);
        const scale = Math.sqrt(Math.abs(ctm[0] * ctm[3] - ctm[1] * ctm[2]));
        const widthPt = stroke.getLineWidth() * scale;
        Boolean.match(widthPt > 0 && widthPt < flags.minStrokePt, {
            onTrue: () => {
                flags.minStrokePt = widthPt;
            },
            onFalse: () => undefined,
        });
        Boolean.match(widthPt > 0 && widthPt < hairlineThresholdPt, {
            onTrue: () => {
                hairlines.push(
                    HairlineInfo.make({
                        widthPt,
                        colorSpace: csName,
                        bounds: Paper.rect(rect[0], rect[1], rect[2], rect[3]),
                    }),
                );
            },
            onFalse: () => undefined,
        });
    };

    const recordImage = (image: Image, ctm: Matrix, alpha: number): void => {
        recordAlpha(alpha);
        const cs = image.getColorSpace();
        const csName = recordColorSpace(cs);
        const csType = Option.fromNullishOr(cs).pipe(
            Option.map((space) => space.getType()),
            Option.getOrElse(() => 'None'),
        );
        const widthPt = Math.hypot(ctm[0], ctm[1]);
        const heightPt = Math.hypot(ctm[2], ctm[3]);
        const widthPx = image.getWidth();
        const heightPx = image.getHeight();
        const effectiveDpiX = Boolean.match(widthPt > 0, { onTrue: () => widthPx / (widthPt / 72), onFalse: () => 0 });
        const effectiveDpiY = Boolean.match(heightPt > 0, { onTrue: () => heightPx / (heightPt / 72), onFalse: () => 0 });
        const rect = Rect.transform([0, 0, 1, 1], ctm);
        recordRect(rect);
        images.push(
            ImageInfo.make({
                widthPx,
                heightPx,
                bitsPerComponent: image.getBitsPerComponent(),
                components: image.getNumberOfComponents(),
                colorSpace: csName,
                colorSpaceType: csType,
                effectiveDpiX,
                effectiveDpiY,
                imageMask: image.getImageMask(),
                bounds: Paper.rect(rect[0], rect[1], rect[2], rect[3]),
            }),
        );
    };

    const recordMask = (): void => {
        flags.hasSoftMask = true;
        flags.hasTransparency = true;
    };

    const recordGroup = (cs: ColorSpace, blendmode: BlendMode, alpha: number): void => {
        recordColorSpace(cs);
        recordAlpha(alpha);
        Boolean.match(blendmode !== 'Normal', {
            onTrue: () => {
                blendModes.add(blendmode);
                flags.hasTransparency = true;
            },
            onFalse: () => undefined,
        });
    };

    const snapshot = (pageIndex: number, fonts: readonly FontInfo[]): PageInventory =>
        PageInventory.make({
            pageIndex,
            fonts,
            images,
            colorSpaces: [...colorSpaces],
            spotColors: [...spotColors],
            hasDeviceRgb: flags.hasDeviceRgb,
            hasDeviceCmyk: flags.hasDeviceCmyk,
            hasDeviceGray: flags.hasDeviceGray,
            hasTransparency: flags.hasTransparency,
            hasSoftMask: flags.hasSoftMask,
            blendModes: [...blendModes],
            minStrokePt: Boolean.match(Number.isFinite(flags.minStrokePt), {
                onTrue: () => Option.some(flags.minStrokePt),
                onFalse: () => Option.none(),
            }),
            hairlines,
            paintedBounds: unionRects(bounds),
        });

    return { recordColorSpace, recordAlpha, recordRect, recordStroke, recordImage, recordMask, recordGroup, snapshot } as const;
};

const readPageInventory = (doc: PDFDocument, pageIndex: number, hairlineThresholdPt = DEFAULT_HAIRLINE_PT): Effect.Effect<PageInventory, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.inventory');
            const pageObj = page.getObject();
            const fonts = collectResourceFonts(pageObj);
            const collector = createPaintCollector(collectResourceSpots(pageObj), hairlineThresholdPt);
            const emptyStroke = yield* acquireStrokeState();
            const device = yield* acquireDevice({
                fillPath: (...args) => {
                    const [path, , ctm, cs, , alpha] = args;
                    collector.recordColorSpace(cs);
                    collector.recordAlpha(alpha);
                    collector.recordRect(path.getBounds(emptyStroke, ctm));
                },
                strokePath: (...args) => {
                    const [path, stroke, ctm, cs, , alpha] = args;
                    collector.recordStroke(path, stroke, ctm, cs, alpha);
                },
                fillText: (...args) => {
                    const [text, ctm, cs, , alpha] = args;
                    collector.recordColorSpace(cs);
                    collector.recordAlpha(alpha);
                    collector.recordRect(text.getBounds(emptyStroke, ctm));
                },
                strokeText: (...args) => {
                    const [text, stroke, ctm, cs, , alpha] = args;
                    collector.recordColorSpace(cs);
                    collector.recordAlpha(alpha);
                    collector.recordRect(text.getBounds(stroke, ctm));
                },
                fillImage: (image, ctm, alpha) => {
                    collector.recordImage(image, ctm, alpha);
                },
                fillImageMask: (...args) => {
                    const [image, ctm, cs, , alpha] = args;
                    collector.recordColorSpace(cs);
                    collector.recordImage(image, ctm, alpha);
                },
                fillShade: (...args) => {
                    const [shade, , alpha] = args;
                    collector.recordAlpha(alpha);
                    collector.recordRect(shade.getBounds());
                },
                beginMask: () => {
                    collector.recordMask();
                },
                beginGroup: (...args) => {
                    collector.recordGroup(args[1], args[4], args[5]);
                },
            });
            yield* Effect.try({
                try: () => {
                    page.runPageContents(device, Matrix.identity);
                },
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to walk page ${pageIndex} contents` }, 'PdfDocument.inventory'),
            });
            return collector.snapshot(pageIndex, fonts);
        }),
    );

const extractPageText = (doc: PDFDocument, pageIndex: number): Effect.Effect<string, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.text');
            const stext = yield* acquireStructuredText(page);
            return stext.asText();
        }),
    );

const encodePixmap = (pixmap: Pixmap, format: RenderFormat, jpegQuality: number): Effect.Effect<Uint8Array, PdfError> =>
    Effect.try({
        try: () =>
            Match.value(format).pipe(
                Match.when('png', () => new Uint8Array(pixmap.asPNG())),
                Match.when('jpeg', () => new Uint8Array(pixmap.asJPEG(jpegQuality, false))),
                Match.when('raw', () => new Uint8Array(pixmap.getPixels())),
                Match.exhaustive,
            ),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to encode rendered pixmap as ${format}` }, 'PdfDocument.render'),
    });

const renderPageToOutput = (doc: PDFDocument, pageIndex: number, options?: RenderOptions): Effect.Effect<RenderedPage, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const dpi = options?.dpi ?? DEFAULT_RENDER_DPI;
            const colorspace: RenderColorSpace = options?.colorspace ?? 'rgb';
            const format: RenderFormat = options?.format ?? 'png';
            const alpha = options?.alpha ?? false;
            const box: PageBoxKind = options?.box ?? 'CropBox';
            const jpegQuality = options?.jpegQuality ?? DEFAULT_JPEG_QUALITY;
            yield* Effect.filterOrFail(
                Effect.succeed(dpi),
                (value) => Number.isFinite(value) && value > 0 && value <= 2400,
                () => PdfError.of({ _tag: 'Geometry', detail: `render dpi ${dpi} must be in (0, 2400]` }, 'PdfDocument.render')(),
            );
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.render');
            const scale = dpi / 72;
            const pixmap = yield* acquirePixmap(() => page.toPixmap(Matrix.scale(scale, scale), RENDER_COLOR_SPACES[colorspace](), alpha, true, undefined, box), 'PdfDocument.render');
            const data = yield* encodePixmap(pixmap, format, jpegQuality);
            return RenderedPage.make({
                pageIndex,
                width: pixmap.getWidth(),
                height: pixmap.getHeight(),
                dpi,
                colorspace,
                format,
                components: pixmap.getNumberOfComponents(),
                hasAlpha: pixmap.getAlpha() !== 0,
                data,
            });
        }),
    );

const updatePageBox = (doc: PDFDocument, pageIndex: number, box: PageBoxKind, rect: PaperRectValue): Effect.Effect<void, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.setPageBox');
            yield* Effect.try({
                try: () => {
                    page.setPageBox(box, [rect.x0, rect.y0, rect.x1, rect.y1]);
                },
                catch: PdfError.of({ _tag: 'Geometry', detail: `failed to set ${box} on page ${pageIndex}` }, 'PdfDocument.setPageBox'),
            });
        }),
    );

const formatSaveFlags = (options?: SaveOptions): string =>
    [
        Boolean.match(options?.clean ?? true, { onTrue: () => 'clean', onFalse: () => '' }),
        Boolean.match(options?.compress ?? true, { onTrue: () => 'compress', onFalse: () => '' }),
        Boolean.match(options?.linearize ?? false, { onTrue: () => 'linearize', onFalse: () => '' }),
        Option.fromUndefinedOr(options?.garbage).pipe(
            Option.filter((level) => level > 0),
            Option.map((level) => `garbage=${level}`),
            Option.getOrElse(() => 'garbage=3'),
        ),
    ]
        .filter((flag) => flag.length > 0)
        .join(',');

const savePdfDoc = (doc: PDFDocument, options?: SaveOptions): Effect.Effect<Uint8Array, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            yield* Boolean.match(options?.subsetFonts ?? false, {
                onFalse: () => Effect.void,
                onTrue: () =>
                    Effect.try({
                        try: () => {
                            doc.subsetFonts();
                        },
                        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to subset fonts before save' }, 'PdfDocument.save'),
                    }),
            });
            const flags = formatSaveFlags(options);
            const buffer = yield* acquireBuffer(() => doc.saveToBuffer(flags), 'PdfDocument.save');
            return new Uint8Array(buffer.asUint8Array());
        }),
    );

const openHandle = (bytes: Uint8Array, options?: { readonly password?: string }): Effect.Effect<PdfHandle, PdfError, Scope.Scope> =>
    Effect.gen(function* () {
        const doc = yield* acquirePdfDoc(bytes, options?.password);
        return {
            pageCount: doc.countPages(),
            metadata: readMetadata(doc, bytes, options?.password),
            outlines: readOutlines(doc),
            boxes: (pageIndex) => readPageBoxes(doc, pageIndex),
            inventory: (pageIndex, hairlineThresholdPt) => readPageInventory(doc, pageIndex, hairlineThresholdPt),
            text: (pageIndex) => extractPageText(doc, pageIndex),
            render: (pageIndex, renderOptions) => renderPageToOutput(doc, pageIndex, renderOptions),
            setPageBox: (pageIndex, box, rect) => updatePageBox(doc, pageIndex, box, rect),
            save: (saveOptions) => savePdfDoc(doc, saveOptions),
        } satisfies PdfHandle;
    });

const inspectDocument = Effect.fn('PdfDocument.inspect')(function* (bytes: Uint8Array, options?: { readonly password?: string; readonly hairlineThresholdPt?: number }) {
    const handle = yield* openHandle(bytes, options);
    const indices = Array.makeBy(handle.pageCount, (idx) => idx);
    const metadata = yield* handle.metadata;
    const pages = yield* Effect.forEach(indices, (idx) => handle.boxes(idx));
    const inventories = yield* Effect.forEach(indices, (idx) => handle.inventory(idx, options?.hairlineThresholdPt));
    return DocumentInspection.make({ metadata, pages, inventories });
}, Effect.scoped);

const cleanDocument = Effect.fn('PdfDocument.clean')(function* (bytes: Uint8Array, options?: SaveOptions & { readonly password?: string }) {
    const handle = yield* openHandle(bytes, options?.password === undefined ? undefined : { password: options.password });
    return yield* handle.save(options);
}, Effect.scoped);

const acquireEmptyPdfDoc = (operation: string): Effect.Effect<PDFDocument, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => new PDFDocument(),
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate output PDF document' }, operation),
        }),
        destroyQuietly,
    );

const acquireGraftMap = (dst: PDFDocument, operation: string): Effect.Effect<PDFGraftMap, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({
            try: () => dst.newGraftMap(),
            catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate PDF graft map' }, operation),
        }),
        destroyQuietly,
    );

const graftPages = (dst: PDFDocument, src: PDFDocument, pageIndices: readonly number[], operation: string): Effect.Effect<void, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const pageCount = src.countPages();
            yield* Effect.forEach(pageIndices, (pageIndex) =>
                Boolean.match(Number.isInteger(pageIndex) && pageIndex >= 0 && pageIndex < pageCount, {
                    onTrue: () => Effect.void,
                    onFalse: () => Effect.fail(PdfError.of({ _tag: 'PageOutOfRange', page: pageIndex, pageCount }, operation)()),
                }),
            );
            const graftMap = yield* acquireGraftMap(dst, operation);
            yield* Effect.try({
                try: () => {
                    pageIndices.forEach((pageIndex) => {
                        graftMap.graftPage(-1, src, pageIndex);
                    });
                },
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to graft PDF pages' }, operation),
            });
        }),
    );

const graftMergeSource = (dst: PDFDocument, source: MergeSource, defaultPassword?: string): Effect.Effect<void, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const src = yield* acquirePdfDoc(source.bytes, source.password ?? defaultPassword);
            const indices = Array.makeBy(src.countPages(), (idx) => idx);
            yield* graftPages(dst, src, indices, 'PdfDocument.merge');
        }),
    );

const mergeDocuments = Effect.fn('PdfDocument.merge')(function* (sources: readonly MergeSource[], options?: SaveOptions & { readonly password?: string }) {
    yield* Effect.filterOrFail(
        Effect.succeed(sources.length),
        (count) => count > 0,
        () => PdfError.of({ _tag: 'Geometry', detail: 'merge requires at least one source PDF' }, 'PdfDocument.merge')(),
    );
    const dst = yield* acquireEmptyPdfDoc('PdfDocument.merge');
    yield* Effect.forEach(sources, (source) => graftMergeSource(dst, source, options?.password));
    return yield* savePdfDoc(dst, options);
}, Effect.scoped);

const splitRange = (src: PDFDocument, range: PageRangeInput, options?: SaveOptions): Effect.Effect<Uint8Array, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const end = range.end ?? range.start;
            yield* Effect.filterOrFail(
                Effect.succeed(range.start <= end && range.start >= 0),
                (valid) => valid,
                () => PdfError.of({ _tag: 'Geometry', detail: `invalid page range [${range.start}, ${end}]` }, 'PdfDocument.split')(),
            );
            const dst = yield* acquireEmptyPdfDoc('PdfDocument.split');
            const indices = Array.makeBy(end - range.start + 1, (offset) => range.start + offset);
            yield* graftPages(dst, src, indices, 'PdfDocument.split');
            return yield* savePdfDoc(dst, options);
        }),
    );

const splitDocument = Effect.fn('PdfDocument.split')(function* (bytes: Uint8Array, ranges: readonly PageRangeInput[], options?: SaveOptions & { readonly password?: string }) {
    yield* Effect.filterOrFail(
        Effect.succeed(ranges.length),
        (count) => count > 0,
        () => PdfError.of({ _tag: 'Geometry', detail: 'split requires at least one page range' }, 'PdfDocument.split')(),
    );
    const src = yield* acquirePdfDoc(bytes, options?.password);
    return yield* Effect.forEach(ranges, (range) => splitRange(src, range, options));
}, Effect.scoped);

const extractDocumentPages = Effect.fn('PdfDocument.extract')(function* (bytes: Uint8Array, pageIndices: readonly number[], options?: SaveOptions & { readonly password?: string }) {
    yield* Effect.filterOrFail(
        Effect.succeed(pageIndices.length),
        (count) => count > 0,
        () => PdfError.of({ _tag: 'Geometry', detail: 'extract requires at least one page index' }, 'PdfDocument.extract')(),
    );
    const src = yield* acquirePdfDoc(bytes, options?.password);
    const dst = yield* acquireEmptyPdfDoc('PdfDocument.extract');
    yield* graftPages(dst, src, pageIndices, 'PdfDocument.extract');
    return yield* savePdfDoc(dst, options);
}, Effect.scoped);

const appendPageStream = (doc: PDFDocument, pageObj: PDFObject, ops: string): void => {
    const opsStream = doc.addStream(ops, doc.newDictionary());
    const contents = pageObj.get('Contents');
    Boolean.match(contents.isNull(), {
        onTrue: () => {
            pageObj.put('Contents', opsStream);
        },
        onFalse: () =>
            Boolean.match(contents.isArray(), {
                onTrue: () => {
                    contents.push(opsStream);
                },
                onFalse: () => {
                    const arr = doc.newArray();
                    [contents, opsStream].forEach((entry) => {
                        arr.push(entry);
                    });
                    pageObj.put('Contents', arr);
                },
            }),
    });
};

const applyMarksToPage = (doc: PDFDocument, pageIndex: number, options?: PrinterMarksOptions): Effect.Effect<void, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const page = yield* acquirePage(doc, pageIndex, 'PdfDocument.addPrinterMarks');
            const obj = page.getObject();
            const rawBounds = page.getBounds(Page.MEDIA_BOX);
            const fallbackMedia = Paper.rect(rawBounds[0], rawBounds[1], rawBounds[2], rawBounds[3]);
            const media = Option.getOrElse(readPdfRect(obj.getInheritable('MediaBox')), () => fallbackMedia);
            const bleedPt = options?.bleedPt ?? Paper.toPoints(3, 'mm');
            const trim = yield* Option.match(readPdfRect(obj.get('TrimBox')), {
                onSome: Effect.succeed,
                onNone: () => Effect.fromResult(Paper.rectInset(media, bleedPt)),
            });
            const ops = yield* Effect.fromResult(
                Paper.printerMarks(trim, media, {
                    ...(options?.crop === undefined ? {} : { crop: options.crop }),
                    ...(options?.registration === undefined ? {} : { registration: options.registration }),
                    ...(options?.colourBars === undefined ? {} : { colourBars: options.colourBars }),
                    ...(options?.registrationColour === undefined ? {} : { registrationColour: options.registrationColour }),
                    ...(options?.artifact === undefined ? {} : { artifact: options.artifact }),
                }),
            );
            page.setPageBox('TrimBox', [trim.x0, trim.y0, trim.x1, trim.y1]);
            appendPageStream(doc, obj, `\n${ops}\n`);
        }),
    );

const applyPrinterMarks = Effect.fn('PdfDocument.addPrinterMarks')(function* (bytes: Uint8Array, options?: PrinterMarksOptions) {
    const doc = yield* acquirePdfDoc(bytes, options?.password);
    const indices = Array.makeBy(doc.countPages(), (idx) => idx);
    yield* Effect.forEach(indices, (idx) => applyMarksToPage(doc, idx, options));
    return yield* savePdfDoc(doc, { clean: true, compress: true, garbage: 3 });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfDocument };
