import { inflateSync } from 'node:zlib';
import { Array, Boolean, Context, Effect, Layer, Match, Number, Option, Record, type Scope, Struct } from 'effect';
import { type BlendMode, ColorSpace, Device, Document, type DocumentPermission, enableICC, type Image, Matrix, Page, type PageBox, type Path, type PDFAnnotationType, PDFDocument, type PDFObject, type PDFPage, type Pixmap, type Quad, Rect, type Shade, StrokeState, type Text } from 'mupdf';
import { type FillFormOptions, fillForm, type FlattenFormOptions, flattenForm, type FormFillValue, listSignatures, type PrinterMarksOptions, readFormFields, setInflateImpl } from 'pdfnative';
import { PdfError } from '#/error';
import { Paper } from '#/paper';

// --- [TYPES] ---------------------------------------------------------------------------

type PaperRectValue = ReturnType<Paper['toRect']>;
type RenderColorSpace = keyof typeof RENDER_COLOR_SPACES;
type RenderFormat = 'png' | 'jpeg' | 'raw';
type PageLabelStyle = 'D' | 'R' | 'r' | 'A' | 'a' | '';
type RawOutlineItem = NonNullable<ReturnType<PDFDocument['loadOutline']>>[number];

interface OutlineNode {
    readonly title: string;
    readonly page: Option.Option<number>;
    readonly uri: Option.Option<string>;
    readonly open: boolean;
    readonly children: readonly OutlineNode[];
}

interface PageFont {
    readonly resourceName: string;
    readonly baseFont: string;
    readonly subtype: string;
    readonly embedded: boolean;
    readonly subset: boolean;
    readonly hasToUnicode: boolean;
}

interface PageAnnotation {
    readonly type: PDFAnnotationType;
    readonly rect: PaperRectValue;
    readonly isWidget: boolean;
    readonly contents: Option.Option<string>;
    readonly author: Option.Option<string>;
}

interface RenderOptions {
    readonly dpi?: number;
    readonly colorspace?: RenderColorSpace;
    readonly box?: PageBox;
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

interface ApplyMarksOptions extends PrinterMarksOptions {
    readonly password?: string;
    readonly bleedPoints?: number;
    readonly registrationColour?: boolean;
    readonly artifact?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUBSET_PREFIX_PATTERN = /^[A-Z]{6}\+/u;
const MUPDF_SEPARATION_PATTERN = /^Separation\([^,]+,(?<spot>[^)]+)\)$/u;
const DEFAULT_HAIRLINE_POINTS = 0.25;
const DEFAULT_RENDER_DPI = 150;
const DEFAULT_JPEG_QUALITY = 90;
const PERMISSION_KEYS: readonly DocumentPermission[] = ['print', 'copy', 'edit', 'annotate', 'form', 'accessibility', 'assemble', 'print-hq'];

const RENDER_COLOR_SPACES = { rgb: () => ColorSpace.DeviceRGB, cmyk: () => ColorSpace.DeviceCMYK, gray: () => ColorSpace.DeviceGray } as const;

// --- [SERVICES] ------------------------------------------------------------------------

class PdfDocument extends Context.Service<PdfDocument>()('@rasm/pdf/document/PdfDocument', {
    make: Effect.sync(() => {
        enableICC();
        setInflateImpl(inflateSync);
        return {
            open: openHandle,
            inspect: inspectDocument,
            clean: cleanDocument,
            merge: mergeDocuments,
            split: splitDocument,
            extract: extractDocumentPages,
            rearrange: rearrangeDocumentPages,
            addPrinterMarks: applyPrinterMarks,
            fillForm: fillDocumentForm,
            flattenForm: flattenDocumentForm,
        } as const;
    }),
}) {
    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfDocument, PdfDocument.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const destroyQuietly = (resource: { destroy(): void }): Effect.Effect<void> =>
    Effect.sync(() => {
        resource.destroy();
    });

const acquireMuPdf = <Resource extends { destroy(): void }>(create: () => Resource, operation: string, detail: string): Effect.Effect<Resource, PdfError, Scope.Scope> => Effect.acquireRelease(Effect.try({ try: create, catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail }, operation) }), destroyQuietly);

const authenticatePdfDocument = (pdfDocument: PDFDocument, password?: string): Effect.Effect<PDFDocument, PdfError> =>
    Boolean.match(pdfDocument.needsPassword(), {
        onFalse: () => Effect.succeed(pdfDocument),
        onTrue: () =>
            Option.match(Option.fromUndefinedOr(password), {
                onNone: () => destroyQuietly(pdfDocument).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Encrypted', detail: 'document requires a password' }, 'PdfDocument.open')()))),
                onSome: (secret) =>
                    Boolean.match(pdfDocument.authenticatePassword(secret) !== 0, {
                        onTrue: () => Effect.succeed(pdfDocument),
                        onFalse: () => destroyQuietly(pdfDocument).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Encrypted', detail: 'invalid document password' }, 'PdfDocument.open')()))),
                    }),
            }),
    });

const acquirePdfDocument = (bytes: Uint8Array, password?: string): Effect.Effect<PDFDocument, PdfError, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.try({ try: () => Document.openDocument(bytes, 'application/pdf'), catch: PdfError.of({ _tag: 'Malformed', detail: 'failed to open PDF document' }, 'PdfDocument.open') }).pipe(
            Effect.flatMap((document) =>
                Option.match(Option.fromNullishOr(document.asPDF()), {
                    onNone: () => destroyQuietly(document).pipe(Effect.andThen(Effect.fail(PdfError.of({ _tag: 'Malformed', detail: 'input bytes are not a valid PDF document' }, 'PdfDocument.open')()))),
                    onSome: (pdfDocument) => authenticatePdfDocument(pdfDocument, password),
                }),
            ),
        ),
        destroyQuietly,
    );

const withPage = <Output>(document: PDFDocument, pageIndex: number, operation: string, run: (page: PDFPage) => Effect.Effect<Output, PdfError, Scope.Scope>): Effect.Effect<Output, PdfError> => {
    const pageCount = document.countPages();
    return PdfError.ensure(Number.Number.isInteger(pageIndex) && pageIndex >= 0 && pageIndex < pageCount, { _tag: 'PageOutOfRange', page: pageIndex, pageCount }, operation).pipe(
        Effect.andThen(acquireMuPdf(() => document.loadPage(pageIndex), operation, `failed to load page ${pageIndex}`)),
        Effect.flatMap(run),
        Effect.scoped,
    );
};

const acquireDevice = (callbacks: {
    readonly fillPath?: (path: Path, evenOdd: boolean, ctm: Matrix, colorSpace: ColorSpace, color: number[], alpha: number) => void;
    readonly strokePath?: (path: Path, stroke: StrokeState, ctm: Matrix, colorSpace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillText?: (text: Text, ctm: Matrix, colorSpace: ColorSpace, color: number[], alpha: number) => void;
    readonly strokeText?: (text: Text, stroke: StrokeState, ctm: Matrix, colorSpace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillImage?: (image: Image, ctm: Matrix, alpha: number) => void;
    readonly fillImageMask?: (image: Image, ctm: Matrix, colorSpace: ColorSpace, color: number[], alpha: number) => void;
    readonly fillShade?: (shade: Shade, ctm: Matrix, alpha: number) => void;
    readonly beginMask?: (bbox: Rect, luminosity: boolean, colorSpace: ColorSpace, color: number[]) => void;
    readonly beginGroup?: (bbox: Rect, colorSpace: ColorSpace, isolated: boolean, knockout: boolean, blendmode: BlendMode, alpha: number) => void;
}): Effect.Effect<Device, PdfError, Scope.Scope> =>
    Effect.acquireRelease(Effect.try({ try: () => new Device(callbacks), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to allocate MuPDF inspection device' }, 'PdfDocument.inventory') }), (device) =>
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

const readPdfString = (object: PDFObject): Option.Option<string> =>
    Match.value(object).pipe(
        Match.when(
            (entry) => !entry.isNull() && entry.isName(),
            (entry) => nonEmptyOption(entry.asName()),
        ),
        Match.when(
            (entry) => !entry.isNull() && entry.isString(),
            (entry) => nonEmptyOption(entry.asString()),
        ),
        Match.orElse(() => Option.none()),
    );

const readPdfRect = (object: PDFObject): Option.Option<PaperRectValue> =>
    Boolean.match(!object.isNull() && object.isArray() && object.length === 4, {
        onFalse: () => Option.none(),
        onTrue: () => {
            const values = Array.makeBy(4, (index) => object.get(index).asNumber());
            const [x0, y0 = 0, x1 = 0, y1 = 0] = values;
            return values.every(Number.Number.isFinite) ? Option.some(Paper.Rect.fromBounds(x0, y0, x1, y1)) : Option.none();
        },
    });

const readDictionaryEntries = (dictionary: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const entries: (readonly [string, PDFObject])[] = [];
    Boolean.match(!dictionary.isNull() && dictionary.isDictionary(), {
        onFalse: () => undefined,
        onTrue: () => {
            dictionary.forEach((value, key) => {
                entries.push([`${key}`, value]);
            });
        },
    });
    return entries;
};

const readOutputIntents = (document: PDFDocument) => {
    const intents = document.getTrailer().get('Root', 'OutputIntents');
    return !intents.isNull() && intents.isArray()
        ? Array.makeBy(intents.length, (index) => intents.get(index))
              .filter((entry) => !entry.isNull() && entry.isDictionary())
              .map((entry) => {
                  const destProfile = entry.get('DestOutputProfile');
                  const hasDestProfile = !destProfile.isNull() && destProfile.isStream();
                  const componentsObject = destProfile.get('N');
                  return {
                      subtype: Option.getOrElse(readPdfString(entry.get('S')), () => 'Unknown'),
                      outputConditionIdentifier: readPdfString(entry.get('OutputConditionIdentifier')),
                      outputCondition: readPdfString(entry.get('OutputCondition')),
                      info: readPdfString(entry.get('Info')),
                      registryName: readPdfString(entry.get('RegistryName')),
                      hasDestProfile,
                      profileComponents: hasDestProfile && componentsObject.isNumber() ? Option.some(Math.trunc(componentsObject.asNumber())) : Option.none(),
                  };
              })
        : [];
};

const readMetadata = (document: PDFDocument, sourceBytes: Uint8Array, password?: string) =>
    Effect.try({
        try: () => {
            const rawVersion = document.getVersion();
            const meta = (key: string) => nonEmptyOption(document.getMetaData(key));
            return {
                version: `${Math.floor(rawVersion / 10)}.${rawVersion % 10}`,
                pageCount: document.countPages(),
                title: meta(Document.META_INFO_TITLE),
                author: meta(Document.META_INFO_AUTHOR),
                subject: meta(Document.META_INFO_SUBJECT),
                keywords: meta(Document.META_INFO_KEYWORDS),
                creator: meta(Document.META_INFO_CREATOR),
                producer: meta(Document.META_INFO_PRODUCER),
                creationDate: meta(Document.META_INFO_CREATIONDATE),
                modificationDate: meta(Document.META_INFO_MODIFICATIONDATE),
                language: nonEmptyOption(document.getLanguage()),
                trapped: readPdfString(document.getTrailer().get('Info', 'Trapped')),
                encrypted: meta(Document.META_ENCRYPTION).pipe(
                    Option.map((encryption) => encryption !== 'None'),
                    Option.getOrElse(() => false),
                ),
                repaired: document.wasRepaired(),
                permissions: PERMISSION_KEYS.filter((permission) => document.hasPermission(permission)),
                embeddedFiles: Struct.keys(document.getEmbeddedFiles()),
                outputIntents: readOutputIntents(document),
                signatures: Option.getOrElse(
                    Option.liftThrowable(() => listSignatures(sourceBytes))().pipe(
                        Option.map((entries) => entries.map((entry) => ({ fieldName: nonEmptyOption(entry.fieldName), subFilter: entry.subFilter, isDocTimestamp: entry.isDocTimestamp, isPlaceholder: entry.isPlaceholder, byteRangeLength: entry.byteRange.length }))),
                    ),
                    () => [],
                ),
                formFields: Option.getOrElse(Option.liftThrowable(() => readFormFields(sourceBytes, password === undefined ? undefined : { password }))().pipe(Option.map((fields) => fields.map(({ name, type, readOnly, required }) => ({ name, fieldType: type, readOnly, required })))), () => []),
            };
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to read document metadata' }, 'PdfDocument.metadata'),
    });

const mapOutlineItems = (items: readonly RawOutlineItem[]): readonly OutlineNode[] =>
    items.map((item) => ({
        title: item.title ?? '',
        page: Option.fromUndefinedOr(item.page),
        uri: nonEmptyOption(item.uri),
        open: item.open,
        children: Option.match(Option.fromUndefinedOr(item.down), { onNone: () => [], onSome: mapOutlineItems }),
    }));

const readOutlines = (document: PDFDocument): Effect.Effect<readonly OutlineNode[], PdfError> =>
    Effect.try({
        try: () => Option.match(Option.fromNullishOr(document.loadOutline()), { onNone: () => [], onSome: mapOutlineItems }),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to read document outlines' }, 'PdfDocument.outlines'),
    });

const extractPageGeometry = (page: PDFPage, pageIndex: number) => {
    const pageObject = page.getObject();
    const fallbackBounds = page.getBounds(Page.MEDIA_BOX);
    const media = Option.getOrElse(readPdfRect(pageObject.getInheritable('MediaBox')), () => Paper.Rect.fromBounds(fallbackBounds[0], fallbackBounds[1], fallbackBounds[2], fallbackBounds[3]));
    const crop = readPdfRect(pageObject.getInheritable('CropBox'));
    const bleed = readPdfRect(pageObject.get('BleedBox'));
    const trim = readPdfRect(pageObject.get('TrimBox'));
    const art = readPdfRect(pageObject.get('ArtBox'));
    const rotationObject = pageObject.getInheritable('Rotate');
    const rotation = !rotationObject.isNull() && rotationObject.isNumber() ? ((Math.trunc(rotationObject.asNumber()) % 360) + 360) % 360 : 0;
    const referenceRect = Option.getOrElse(trim, () => Option.getOrElse(crop, () => media));
    const closest = Array.head(Paper.matchSize(referenceRect.width, referenceRect.height, { unit: 'pt', limit: 1 })).pipe(Option.filter((entry) => entry.differenceMm <= 2));
    return {
        pageIndex,
        label: page.getLabel(),
        rotation,
        boxes: Paper.PageBoxes.make({ media, crop, bleed, trim, art }),
        matchedFormat: closest.pipe(Option.map((entry) => entry.paper.name)),
        matchedRotated: closest.pipe(
            Option.map((entry) => entry.rotated),
            Option.getOrElse(() => false),
        ),
    };
};

const readPageAnnotations = (page: PDFPage): readonly PageAnnotation[] =>
    page.getAnnotations().map((annotation) => {
        const type = annotation.getType();
        const rect = annotation.getBounds();
        return {
            type,
            rect: Paper.Rect.fromBounds(rect[0], rect[1], rect[2], rect[3]),
            isWidget: type === 'Widget',
            contents: nonEmptyOption(annotation.getContents()),
            author: nonEmptyOption(annotation.getAuthor()),
        };
    });

const hasEmbeddedFontStream = (descriptor: PDFObject): boolean => !descriptor.isNull() && descriptor.isDictionary() && (!descriptor.get('FontFile').isNull() || !descriptor.get('FontFile2').isNull() || !descriptor.get('FontFile3').isNull());

const isFontEmbedded = (fontObject: PDFObject, subtype: string): boolean =>
    Match.value(subtype).pipe(
        Match.when('Type3', () => true),
        Match.when('Type0', () => {
            const descendants = fontObject.get('DescendantFonts');
            return !descendants.isNull() && descendants.isArray() && descendants.length > 0 && hasEmbeddedFontStream(descendants.get(0).get('FontDescriptor'));
        }),
        Match.orElse(() => hasEmbeddedFontStream(fontObject.get('FontDescriptor'))),
    );

const readDeviceNSpots = (names: PDFObject): readonly string[] => (!names.isNull() && names.isArray() ? Array.getSomes(Array.makeBy(names.length, (index) => readPdfString(names.get(index)))) : []);

const extractColorSpaceSpots = (colorSpaceObject: PDFObject): readonly string[] => {
    const resolved = colorSpaceObject.resolve();
    return Boolean.match(!resolved.isNull() && resolved.isArray() && resolved.length >= 2, {
        onFalse: () => [],
        onTrue: () =>
            readPdfString(resolved.get(0)).pipe(
                Option.getOrElse(() => ''),
                Match.value,
                Match.when('Separation', () => Option.toArray(readPdfString(resolved.get(1)))),
                Match.when('DeviceN', () => readDeviceNSpots(resolved.get(1))),
                Match.orElse(() => []),
            ),
    });
};

const isPdfTrue = (object: PDFObject): boolean => !object.isNull() && object.isBoolean() && object.asBoolean();

const collectPageResources = (pageObject: PDFObject) => {
    const visitedObjects = new Set<number>();
    const seenFontKeys = new Set<string>();
    const fonts: PageFont[] = [];
    const spotColors = new Set<string>();
    const overprintModes = new Set<number>();
    const state = { hasOverprint: false };

    const recordOnce = (object: PDFObject): boolean =>
        Boolean.match(object.isIndirect(), {
            onFalse: () => true,
            onTrue: () => {
                const objectNumber = object.asIndirect();
                return Boolean.match(visitedObjects.has(objectNumber), {
                    onTrue: () => false,
                    onFalse: () => {
                        visitedObjects.add(objectNumber);
                        return true;
                    },
                });
            },
        });

    const walkResources = (resourcesObject: PDFObject): void => {
        const resolved = resourcesObject.resolve();
        Boolean.match(!resolved.isNull() && resolved.isDictionary() && recordOnce(resourcesObject), {
            onFalse: () => undefined,
            onTrue: () => {
                readDictionaryEntries(resolved.get('Font')).forEach(([resourceName, fontObject]) => {
                    const font = fontObject.resolve();
                    Boolean.match(!font.isNull() && font.isDictionary(), {
                        onFalse: () => undefined,
                        onTrue: () => {
                            const baseFont = Option.getOrElse(readPdfString(font.get('BaseFont')), () => resourceName);
                            const subtype = Option.getOrElse(readPdfString(font.get('Subtype')), () => 'Unknown');
                            const embedded = isFontEmbedded(font, subtype);
                            const key = `${resourceName}\0${baseFont}\0${subtype}\0${embedded}`;
                            Boolean.match(seenFontKeys.has(key), {
                                onTrue: () => undefined,
                                onFalse: () => {
                                    seenFontKeys.add(key);
                                    fonts.push({ resourceName, baseFont, subtype, embedded, subset: SUBSET_PREFIX_PATTERN.test(baseFont), hasToUnicode: !font.get('ToUnicode').isNull() });
                                },
                            });
                        },
                    });
                });

                readDictionaryEntries(resolved.get('ColorSpace')).forEach(([, colorSpaceObject]) => {
                    extractColorSpaceSpots(colorSpaceObject).forEach((spot) => {
                        spotColors.add(spot);
                    });
                });

                readDictionaryEntries(resolved.get('ExtGState')).forEach(([, stateObject]) => {
                    const extState = stateObject.resolve();
                    Boolean.match(!extState.isNull() && extState.isDictionary(), {
                        onFalse: () => undefined,
                        onTrue: () => {
                            state.hasOverprint ||= isPdfTrue(extState.get('OP')) || isPdfTrue(extState.get('op'));
                            const opm = extState.get('OPM');
                            Boolean.match(!opm.isNull() && opm.isNumber(), {
                                onTrue: () => overprintModes.add(Math.trunc(opm.asNumber())),
                                onFalse: () => undefined,
                            });
                        },
                    });
                });

                readDictionaryEntries(resolved.get('XObject')).forEach(([, xobjectReference]) => {
                    const xobject = xobjectReference.resolve();
                    const isForm = !xobject.isNull() && xobject.isDictionary() && Option.getOrElse(readPdfString(xobject.get('Subtype')), () => '') === 'Form';
                    Boolean.match(isForm && recordOnce(xobjectReference), {
                        onTrue: () => walkResources(xobject.get('Resources')),
                        onFalse: () => undefined,
                    });
                });
            },
        });
    };

    walkResources(pageObject.getInheritable('Resources'));
    return { fonts, spotColors: [...spotColors], hasOverprint: state.hasOverprint, overprintModes: [...overprintModes] } as const;
};

const unionRects = (rects: readonly PaperRectValue[]): Option.Option<PaperRectValue> => Array.head(rects).pipe(Option.map((first) => Array.reduce(rects, first, (acc, next) => Paper.Rect.fromBounds(Math.min(acc.x0, next.x0), Math.min(acc.y0, next.y0), Math.max(acc.x1, next.x1), Math.max(acc.y1, next.y1)))));

const createPaintCollector = (resourceSpots: readonly string[], hairlineThresholdPoints: number) => {
    const images: {
        readonly widthPixels: number;
        readonly heightPixels: number;
        readonly bitsPerComponent: number;
        readonly components: number;
        readonly colorSpace: string;
        readonly colorSpaceType: string;
        readonly effectiveDpiX: number;
        readonly effectiveDpiY: number;
        readonly imageMask: boolean;
        readonly bounds: PaperRectValue;
    }[] = [];
    const colorSpaces = new Set<string>();
    const spotColors = new Set<string>(resourceSpots);
    const blendModes = new Set<string>();
    const hairlines: { readonly widthPoints: number; readonly colorSpace: string; readonly bounds: PaperRectValue }[] = [];
    const bounds: PaperRectValue[] = [];
    const flags = { hasTransparency: false, hasSoftMask: false, hasDeviceRgb: false, hasDeviceCmyk: false, hasDeviceGray: false, minStrokePoints: Number.Number.POSITIVE_INFINITY };

    const recordColorSpace = (colorSpace: ColorSpace | null): string =>
        Option.match(Option.fromNullishOr(colorSpace), {
            onNone: () => 'None',
            onSome: (space) => {
                const name = space.getName();
                colorSpaces.add(name);
                flags.hasDeviceRgb ||= space.isRGB();
                flags.hasDeviceCmyk ||= space.isCMYK();
                flags.hasDeviceGray ||= space.isGray();
                Boolean.match(space.getType() === 'Separation' || space.isDeviceN(), { onTrue: () => spotColors.add(MUPDF_SEPARATION_PATTERN.exec(name)?.groups?.['spot'] ?? name), onFalse: () => undefined });
                return name;
            },
        });

    const recordRect = (rect: Rect): void => {
        Boolean.match(Rect.isValid(rect) && !Rect.isEmpty(rect) && !Rect.isInfinite(rect), { onTrue: () => bounds.push(Paper.Rect.fromBounds(rect[0], rect[1], rect[2], rect[3])), onFalse: () => undefined });
    };

    const recordPainted = (rect: Rect, colorSpace: ColorSpace | null, alpha: number): void => {
        recordColorSpace(colorSpace);
        flags.hasTransparency ||= alpha < 0.999;
        recordRect(rect);
    };

    const recordStroke = (path: Path, stroke: StrokeState, ctm: Matrix, colorSpace: ColorSpace, alpha: number): void => {
        const colorSpaceName = recordColorSpace(colorSpace);
        flags.hasTransparency ||= alpha < 0.999;
        const rect = path.getBounds(stroke, ctm);
        recordRect(rect);
        const lineWidth = stroke.getLineWidth();
        const scaleFactor = Math.sqrt(Math.abs(ctm[0] * ctm[3] - ctm[1] * ctm[2]));
        const widthPoints = lineWidth * scaleFactor;
        const isMeasurableStroke = Number.Number.isFinite(widthPoints) && (lineWidth === 0 || scaleFactor > 0);
        flags.minStrokePoints = isMeasurableStroke ? Math.min(flags.minStrokePoints, widthPoints) : flags.minStrokePoints;
        Boolean.match(isMeasurableStroke && widthPoints < hairlineThresholdPoints, {
            onTrue: () => hairlines.push({ widthPoints, colorSpace: colorSpaceName, bounds: Paper.Rect.fromBounds(rect[0], rect[1], rect[2], rect[3]) }),
            onFalse: () => undefined,
        });
    };

    const recordImage = (image: Image, ctm: Matrix, alpha: number): void => {
        flags.hasTransparency ||= alpha < 0.999;
        const colorSpace = image.getColorSpace();
        const widthPoints = Math.hypot(ctm[0], ctm[1]);
        const heightPoints = Math.hypot(ctm[2], ctm[3]);
        const widthPixels = image.getWidth();
        const heightPixels = image.getHeight();
        const rect = Rect.transform([0, 0, 1, 1], ctm);
        recordRect(rect);
        images.push({
            widthPixels,
            heightPixels,
            bitsPerComponent: image.getBitsPerComponent(),
            components: image.getNumberOfComponents(),
            colorSpace: recordColorSpace(colorSpace),
            colorSpaceType: Option.fromNullishOr(colorSpace).pipe(
                Option.map((space) => space.getType()),
                Option.getOrElse(() => 'None'),
            ),
            effectiveDpiX: widthPoints > 0 ? widthPixels / (widthPoints / 72) : 0,
            effectiveDpiY: heightPoints > 0 ? heightPixels / (heightPoints / 72) : 0,
            imageMask: image.getImageMask(),
            bounds: Paper.Rect.fromBounds(rect[0], rect[1], rect[2], rect[3]),
        });
    };

    const recordGroup = (colorSpace: ColorSpace, blendmode: BlendMode, alpha: number): void => {
        recordColorSpace(colorSpace);
        flags.hasTransparency ||= alpha < 0.999 || blendmode !== 'Normal';
        Boolean.match(blendmode !== 'Normal', { onTrue: () => blendModes.add(blendmode), onFalse: () => undefined });
    };

    const recordMask = (): void => {
        flags.hasSoftMask = true;
        flags.hasTransparency = true;
    };

    const snapshot = () => ({
        images,
        colorSpaces: [...colorSpaces],
        spotColors: [...spotColors],
        hasDeviceRgb: flags.hasDeviceRgb,
        hasDeviceCmyk: flags.hasDeviceCmyk,
        hasDeviceGray: flags.hasDeviceGray,
        hasTransparency: flags.hasTransparency,
        hasSoftMask: flags.hasSoftMask,
        blendModes: [...blendModes],
        minStrokePoints: Number.Number.isFinite(flags.minStrokePoints) ? Option.some(flags.minStrokePoints) : Option.none(),
        hairlines,
        paintedBounds: unionRects(bounds),
    });

    return { recordColorSpace, recordPainted, recordRect, recordStroke, recordImage, recordMask, recordGroup, snapshot } as const;
};

const extractPageInventory = Effect.fnUntraced(function* (page: PDFPage, pageIndex: number, hairlineThresholdPoints: number) {
    const pageObject = page.getObject();
    const resources = collectPageResources(pageObject);
    const annotations = readPageAnnotations(page);
    const collector = createPaintCollector(resources.spotColors, hairlineThresholdPoints);
    const emptyStroke = yield* acquireMuPdf(() => new StrokeState({ lineCap: 'Butt', lineJoin: 'Miter', lineWidth: 0, miterLimit: 10 }), 'PdfDocument.inventory', 'failed to allocate stroke state');
    const device = yield* acquireDevice({
        fillPath: (...args) => collector.recordPainted(args[0].getBounds(emptyStroke, args[2]), args[3], args[5]),
        strokePath: (...args) => collector.recordStroke(args[0], args[1], args[2], args[3], args[5]),
        fillText: (...args) => collector.recordPainted(args[0].getBounds(emptyStroke, args[1]), args[2], args[4]),
        strokeText: (...args) => collector.recordPainted(args[0].getBounds(args[1], args[2]), args[3], args[5]),
        fillImage: (image, ctm, alpha) => collector.recordImage(image, ctm, alpha),
        fillImageMask: (...args) => {
            collector.recordColorSpace(args[2]);
            collector.recordImage(args[0], args[1], args[4]);
        },
        fillShade: (...args) => collector.recordPainted(args[0].getBounds(), null, args[2]),
        beginMask: () => collector.recordMask(),
        beginGroup: (...args) => collector.recordGroup(args[1], args[4], args[5]),
    });
    yield* Effect.try({ try: () => page.runPageContents(device, Matrix.identity), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to walk page ${pageIndex} contents` }, 'PdfDocument.inventory') });
    return {
        pageIndex,
        fonts: resources.fonts,
        ...collector.snapshot(),
        hasOverprint: resources.hasOverprint,
        overprintModes: resources.overprintModes,
        annotationCount: annotations.length,
        hasUnflattenedWidgets: annotations.some((annotation) => annotation.isWidget),
    };
}, Effect.scoped);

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

const renderPageToOutput = (document: PDFDocument, pageIndex: number, options?: RenderOptions) => {
    const dpi = options?.dpi ?? DEFAULT_RENDER_DPI;
    const colorspace: RenderColorSpace = options?.colorspace ?? 'rgb';
    const format: RenderFormat = options?.format ?? 'png';
    return PdfError.ensure(Number.Number.isFinite(dpi) && dpi > 0 && dpi <= 2400, { _tag: 'Geometry', detail: `render dpi ${dpi} must be in (0, 2400]` }, 'PdfDocument.render').pipe(
        Effect.andThen(
            withPage(document, pageIndex, 'PdfDocument.render', (page) =>
                Effect.gen(function* () {
                    const scale = dpi / 72;
                    const pixmap = yield* acquireMuPdf(() => page.toPixmap(Matrix.scale(scale, scale), RENDER_COLOR_SPACES[colorspace](), options?.alpha ?? false, true, undefined, options?.box ?? 'CropBox'), 'PdfDocument.render', 'failed to render MuPDF pixmap');
                    const data = yield* encodePixmap(pixmap, format, options?.jpegQuality ?? DEFAULT_JPEG_QUALITY);
                    return { pageIndex, width: pixmap.getWidth(), height: pixmap.getHeight(), dpi, colorspace, format, components: pixmap.getNumberOfComponents(), hasAlpha: pixmap.getAlpha() !== 0, data };
                }),
            ),
        ),
    );
};

const readEmbeddedFileBytes = Effect.fnUntraced(function* (document: PDFDocument, name: string) {
    const fileReference = Option.fromUndefinedOr(document.getEmbeddedFiles()[name]);
    return yield* Option.match(fileReference, {
        onNone: () => Effect.succeed(Option.none<Uint8Array>()),
        onSome: (reference) =>
            Effect.acquireRelease(
                Effect.try({
                    try: () => Option.fromNullishOr(document.getEmbeddedFileContents(reference)),
                    catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to read embedded file "${name}"` }, 'PdfDocument.embeddedFile'),
                }),
                (maybeBuffer) => Option.match(maybeBuffer, { onNone: () => Effect.void, onSome: destroyQuietly }),
            ).pipe(Effect.map(Option.map((buffer) => new Uint8Array(buffer.asUint8Array())))),
    });
}, Effect.scoped);

const formatSaveFlags = (options?: SaveOptions): string => {
    const garbage = options?.garbage ?? 3;
    return [options?.clean === false ? '' : 'clean', options?.compress === false ? '' : 'compress', options?.linearize === true ? 'linearize' : '', garbage > 0 ? `garbage=${garbage}` : ''].filter((flag) => flag.length > 0).join(',');
};

const savePdfDocument = Effect.fnUntraced(function* (document: PDFDocument, options?: SaveOptions) {
    yield* Boolean.match(options?.subsetFonts ?? false, {
        onFalse: () => Effect.void,
        onTrue: () => Effect.try({ try: () => document.subsetFonts(), catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to subset fonts before save' }, 'PdfDocument.save') }),
    });
    const buffer = yield* acquireMuPdf(() => document.saveToBuffer(formatSaveFlags(options)), 'PdfDocument.save', 'failed to save PDF buffer');
    return new Uint8Array(buffer.asUint8Array());
}, Effect.scoped);

const openHandle = Effect.fn('PdfDocument.open')(function* (bytes: Uint8Array, options?: { readonly password?: string | undefined }) {
    const document = yield* acquirePdfDocument(bytes, options?.password);
    return {
        pageCount: document.countPages(),
        metadata: readMetadata(document, bytes, options?.password),
        outlines: readOutlines(document),
        embeddedFile: (name: string) => readEmbeddedFileBytes(document, name),
        annotations: (pageIndex: number) => withPage(document, pageIndex, 'PdfDocument.annotations', (page) => Effect.succeed(readPageAnnotations(page))),
        boxes: (pageIndex: number) => withPage(document, pageIndex, 'PdfDocument.boxes', (page) => Effect.succeed(extractPageGeometry(page, pageIndex))),
        inventory: (pageIndex: number, hairlineThresholdPoints: number = DEFAULT_HAIRLINE_POINTS) => withPage(document, pageIndex, 'PdfDocument.inventory', (page) => extractPageInventory(page, pageIndex, hairlineThresholdPoints)),
        text: (pageIndex: number) => withPage(document, pageIndex, 'PdfDocument.text', (page) => acquireMuPdf(() => page.toStructuredText(''), 'PdfDocument.text', 'failed to extract structured text').pipe(Effect.map((structuredText) => structuredText.asText()))),
        search: (pageIndex: number, needle: string): Effect.Effect<readonly (readonly Quad[])[], PdfError> =>
            withPage(document, pageIndex, 'PdfDocument.search', (page) => acquireMuPdf(() => page.toStructuredText(''), 'PdfDocument.search', 'failed to build structured text for search').pipe(Effect.map((structuredText) => structuredText.search(needle, undefined)))),
        render: (pageIndex: number, renderOptions?: RenderOptions) => renderPageToOutput(document, pageIndex, renderOptions),
        setPageBox: (pageIndex: number, box: PageBox, rect: PaperRectValue) =>
            withPage(document, pageIndex, 'PdfDocument.setPageBox', (page) => Effect.try({ try: () => page.setPageBox(box, [rect.x0, rect.y0, rect.x1, rect.y1]), catch: PdfError.of({ _tag: 'Geometry', detail: `failed to set ${box} on page ${pageIndex}` }, 'PdfDocument.setPageBox') })),
        setPageLabels: (index: number, labelOptions?: { readonly style?: PageLabelStyle; readonly prefix?: string; readonly start?: number }) =>
            Effect.try({
                try: () => document.setPageLabels(index, labelOptions?.style, labelOptions?.prefix, labelOptions?.start),
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: `failed to set page labels at page ${index}` }, 'PdfDocument.setPageLabels'),
            }),
        setMetadata: (entries: Record.ReadonlyRecord<string, string>) =>
            Effect.try({
                try: () => {
                    Record.toEntries(entries).forEach(([key, value]) => {
                        document.setMetaData(key, value);
                    });
                },
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to update document metadata' }, 'PdfDocument.setMetadata'),
            }),
        bake: (bakeOptions?: { readonly annotations?: boolean; readonly widgets?: boolean }) =>
            Effect.try({
                try: () => document.bake(bakeOptions?.annotations ?? true, bakeOptions?.widgets ?? true),
                catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to bake annotations or widgets' }, 'PdfDocument.bake'),
            }),
        save: (saveOptions?: SaveOptions) => savePdfDocument(document, saveOptions),
    } as const;
});

const inspectPage = (document: PDFDocument, pageIndex: number, hairlineThresholdPoints: number) =>
    withPage(document, pageIndex, 'PdfDocument.inspect', (page) => extractPageInventory(page, pageIndex, hairlineThresholdPoints).pipe(Effect.map((inventory) => ({ geometry: extractPageGeometry(page, pageIndex), inventory }))));

const inspectDocument = Effect.fn('PdfDocument.inspect')(function* (bytes: Uint8Array, options?: { readonly password?: string | undefined; readonly hairlineThresholdPoints?: number | undefined }) {
    const document = yield* acquirePdfDocument(bytes, options?.password);
    const hairlineThresholdPoints = options?.hairlineThresholdPoints ?? DEFAULT_HAIRLINE_POINTS;
    const metadata = yield* readMetadata(document, bytes, options?.password);
    const inspectedPages = yield* Effect.forEach(
        Array.makeBy(document.countPages(), (index) => index),
        (pageIndex) => inspectPage(document, pageIndex, hairlineThresholdPoints),
    );
    return { metadata, pages: inspectedPages.map((entry) => entry.geometry), inventories: inspectedPages.map((entry) => entry.inventory) };
}, Effect.scoped);

const cleanDocument = Effect.fn('PdfDocument.clean')(function* (bytes: Uint8Array, options?: SaveOptions & { readonly password?: string }) {
    const document = yield* acquirePdfDocument(bytes, options?.password);
    return yield* savePdfDocument(document, options);
}, Effect.scoped);

const graftPages = Effect.fnUntraced(function* (destination: PDFDocument, source: PDFDocument, pageIndices: readonly number[], operation: string) {
    const pageCount = source.countPages();
    yield* Effect.forEach(pageIndices, (pageIndex) => PdfError.ensure(Number.Number.isInteger(pageIndex) && pageIndex >= 0 && pageIndex < pageCount, { _tag: 'PageOutOfRange', page: pageIndex, pageCount }, operation));
    const graftMap = yield* acquireMuPdf(() => destination.newGraftMap(), operation, 'failed to allocate PDF graft map');
    yield* Effect.try({
        try: () => {
            pageIndices.forEach((pageIndex) => graftMap.graftPage(-1, source, pageIndex));
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to graft PDF pages' }, operation),
    });
}, Effect.scoped);

const graftIntoNewDocument = Effect.fnUntraced(function* (source: PDFDocument, pageIndices: readonly number[], operation: string, options?: SaveOptions) {
    const destination = yield* acquireMuPdf(() => new PDFDocument(), operation, 'failed to allocate output PDF document');
    yield* graftPages(destination, source, pageIndices, operation);
    return yield* savePdfDocument(destination, options);
}, Effect.scoped);

const graftMergeSource = Effect.fnUntraced(function* (destination: PDFDocument, source: { readonly bytes: Uint8Array; readonly password?: string }, defaultPassword?: string) {
    const sourceDocument = yield* acquirePdfDocument(source.bytes, source.password ?? defaultPassword);
    yield* graftPages(
        destination,
        sourceDocument,
        Array.makeBy(sourceDocument.countPages(), (index) => index),
        'PdfDocument.merge',
    );
}, Effect.scoped);

const mergeDocuments = Effect.fn('PdfDocument.merge')(function* (sources: readonly { readonly bytes: Uint8Array; readonly password?: string }[], options?: SaveOptions & { readonly password?: string }) {
    yield* PdfError.ensure(sources.length > 0, { _tag: 'Geometry', detail: 'merge requires at least one source PDF' }, 'PdfDocument.merge');
    const destination = yield* acquireMuPdf(() => new PDFDocument(), 'PdfDocument.merge', 'failed to allocate output PDF document');
    yield* Effect.forEach(sources, (source) => graftMergeSource(destination, source, options?.password));
    return yield* savePdfDocument(destination, options);
}, Effect.scoped);

const splitDocument = Effect.fn('PdfDocument.split')(function* (bytes: Uint8Array, ranges: readonly { readonly start: number; readonly end?: number }[], options?: SaveOptions & { readonly password?: string }) {
    yield* PdfError.ensure(ranges.length > 0, { _tag: 'Geometry', detail: 'split requires at least one page range' }, 'PdfDocument.split');
    const source = yield* acquirePdfDocument(bytes, options?.password);
    return yield* Effect.forEach(ranges, (range) => {
        const end = range.end ?? range.start;
        return PdfError.ensure(Number.Number.isInteger(range.start) && Number.Number.isInteger(end) && Number.between(range.start, { minimum: 0, maximum: end }), { _tag: 'Geometry', detail: `invalid page range [${range.start}, ${end}]` }, 'PdfDocument.split').pipe(
            Effect.andThen(
                graftIntoNewDocument(
                    source,
                    Array.makeBy(end - range.start + 1, (offset) => range.start + offset),
                    'PdfDocument.split',
                    options,
                ),
            ),
        );
    });
}, Effect.scoped);

const extractDocumentPages = Effect.fn('PdfDocument.extract')(function* (bytes: Uint8Array, pageIndices: readonly number[], options?: SaveOptions & { readonly password?: string }) {
    yield* PdfError.ensure(pageIndices.length > 0, { _tag: 'Geometry', detail: 'extract requires at least one page index' }, 'PdfDocument.extract');
    const source = yield* acquirePdfDocument(bytes, options?.password);
    return yield* graftIntoNewDocument(source, pageIndices, 'PdfDocument.extract', options);
}, Effect.scoped);

const rearrangeDocumentPages = Effect.fn('PdfDocument.rearrange')(function* (bytes: Uint8Array, pageIndices: readonly number[], options?: SaveOptions & { readonly password?: string }) {
    yield* PdfError.ensure(pageIndices.length > 0, { _tag: 'Geometry', detail: 'rearrange requires at least one page index' }, 'PdfDocument.rearrange');
    const document = yield* acquirePdfDocument(bytes, options?.password);
    const pageCount = document.countPages();
    yield* Effect.forEach(pageIndices, (pageIndex) => PdfError.ensure(Number.Number.isInteger(pageIndex) && pageIndex >= 0 && pageIndex < pageCount, { _tag: 'PageOutOfRange', page: pageIndex, pageCount }, 'PdfDocument.rearrange'));
    yield* Effect.try({
        try: () => document.rearrangePages([...pageIndices]),
        catch: PdfError.of({ _tag: 'Engine', engine: 'mupdf', detail: 'failed to rearrange PDF pages' }, 'PdfDocument.rearrange'),
    });
    return yield* savePdfDocument(document, options);
}, Effect.scoped);

const fillDocumentForm = Effect.fn('PdfDocument.fillForm')(function* (bytes: Uint8Array, values: Record.ReadonlyRecord<string, FormFillValue>, options?: FillFormOptions) {
    return yield* Effect.try({
        try: () => fillForm(bytes, values, options),
        catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative', detail: 'failed to fill PDF form fields' }, 'PdfDocument.fillForm'),
    });
});

const flattenDocumentForm = Effect.fn('PdfDocument.flattenForm')(function* (bytes: Uint8Array, options?: FlattenFormOptions) {
    return yield* Effect.try({
        try: () => flattenForm(bytes, options),
        catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative', detail: 'failed to flatten PDF form fields' }, 'PdfDocument.flattenForm'),
    });
});

const cloneOwnedDictionary = (document: PDFDocument, target: PDFObject, key: string, source: PDFObject): PDFObject => {
    const owned = document.newDictionary();
    readDictionaryEntries(source.resolve()).forEach(([entryKey, entryValue]) => {
        owned.put(entryKey, entryValue);
    });
    target.put(key, owned);
    return owned;
};

const buildIntegerArray = (document: PDFDocument, values: readonly number[]): PDFObject => {
    const array = document.newArray();
    values.forEach((value) => {
        array.push(document.newInteger(value));
    });
    return array;
};

const ensureRegistrationColorSpace = (document: PDFDocument, pageObject: PDFObject): void => {
    const inheritedResources = pageObject.getInheritable('Resources');
    const existingColorSpaces = inheritedResources.resolve().get('ColorSpace').resolve();
    Boolean.match(existingColorSpaces.get('CSReg').isNull(), {
        onFalse: () => undefined,
        onTrue: () => {
            const resources = cloneOwnedDictionary(document, pageObject, 'Resources', inheritedResources);
            const colorSpaces = cloneOwnedDictionary(document, resources, 'ColorSpace', existingColorSpaces);
            const tintTransform = document.newDictionary();
            tintTransform.put('FunctionType', document.newInteger(2));
            tintTransform.put('Domain', buildIntegerArray(document, [0, 1]));
            tintTransform.put('C0', buildIntegerArray(document, [0, 0, 0, 0]));
            tintTransform.put('C1', buildIntegerArray(document, [1, 1, 1, 1]));
            tintTransform.put('N', document.newInteger(1));
            const separation = document.newArray();
            [document.newName('Separation'), document.newName('All'), document.newName('DeviceCMYK'), tintTransform].forEach((entry) => {
                separation.push(entry);
            });
            colorSpaces.put('CSReg', separation);
        },
    });
};

const appendIsolatedPageStream = (document: PDFDocument, pageObject: PDFObject, operators: string): void => {
    const existing = pageObject.get('Contents');
    Match.value(existing).pipe(
        Match.when(
            (contents) => contents.isNull(),
            () => () => {
                pageObject.put('Contents', document.addStream(`q\n${operators}\nQ\n`, document.newDictionary()));
            },
        ),
        Match.orElse((contents) => () => {
            const openState = document.addStream('q\n', document.newDictionary());
            const closeAndDraw = document.addStream(`\nQ\n${operators}\n`, document.newDictionary());
            const existingStreams = contents.isArray() ? Array.makeBy(contents.length, (index) => contents.get(index)) : [contents];
            const streamArray = document.newArray();
            [openState, ...existingStreams, closeAndDraw].forEach((entry) => {
                streamArray.push(entry);
            });
            pageObject.put('Contents', streamArray);
        }),
    )();
};

const applyMarksToPage = (document: PDFDocument, pageIndex: number, options: Omit<ApplyMarksOptions, 'password'>): Effect.Effect<void, PdfError> =>
    withPage(document, pageIndex, 'PdfDocument.addPrinterMarks', (page) =>
        Effect.gen(function* () {
            const pageObject = page.getObject();
            const rawBounds = page.getBounds(Page.MEDIA_BOX);
            const media = Option.getOrElse(readPdfRect(pageObject.getInheritable('MediaBox')), () => Paper.Rect.fromBounds(rawBounds[0], rawBounds[1], rawBounds[2], rawBounds[3]));
            const { bleedPoints, ...markOptions } = options;
            const trim = yield* Option.match(readPdfRect(pageObject.get('TrimBox')), { onSome: Effect.succeed, onNone: () => Effect.fromResult(media.inset(bleedPoints ?? Paper.toPoints(3, 'mm'))) });
            const operators = yield* Effect.fromResult(Paper.printerMarks(trim, media, markOptions));
            page.setPageBox('TrimBox', [trim.x0, trim.y0, trim.x1, trim.y1]);
            Boolean.match(markOptions.registrationColour ?? false, {
                onTrue: () => ensureRegistrationColorSpace(document, pageObject),
                onFalse: () => undefined,
            });
            appendIsolatedPageStream(document, pageObject, operators);
        }),
    );

const applyPrinterMarks = Effect.fn('PdfDocument.addPrinterMarks')(function* (bytes: Uint8Array, options?: ApplyMarksOptions) {
    const { password, ...pageMarkOptions } = options ?? {};
    const document = yield* acquirePdfDocument(bytes, password);
    yield* Effect.forEach(
        Array.makeBy(document.countPages(), (index) => index),
        (index) => applyMarksToPage(document, index, pageMarkOptions),
    );
    return yield* savePdfDocument(document, { clean: true, compress: true, garbage: 3 });
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfDocument };
