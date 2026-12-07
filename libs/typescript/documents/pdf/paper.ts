import { Array, Boolean, Match, Option, Result, Schema, Struct } from 'effect';
import { all, find, get, type PaperSize, series, seriesList } from 'papersizes-guide';
import { buildPrinterMarksOps, type PageBox, type PrinterMarksOptions, type PrintOptions, resolvePrintBoxes, validatePrintOptions } from 'pdfnative';
import { type CustomSize, type GetDimensionsResult, get_custom_dimensions, get_service, list_services, type Region, type ServicePublic, type SizeId, type UnitType } from 'printing-services';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type PaperUnit = 'pt' | 'in' | 'mm' | 'cm';
type PrintingServiceId = 'lulu' | 'kdp' | 'officeworks' | 'vistaprint_au' | 'ctrlprint';
type PrintingBindingType = 'paperback' | 'paperback_coil' | 'paperback_wire' | 'paperback_stitch' | 'hardcover' | 'hardcover_jacket';
type PrintingPaperType = 'cream' | 'white' | 'white_coated' | 'white_coated_denser';
type PrintingInkType = 'bw' | 'bw_premium' | 'color' | 'color_premium';

type BookCoverRequest =
    | {
          readonly _tag: 'Service';
          readonly service: PrintingServiceId;
          readonly size: SizeId | { readonly width: number; readonly height: number; readonly unit: 'mm' | 'in' };
          readonly pages: number;
          readonly binding: PrintingBindingType;
          readonly paper?: PrintingPaperType;
          readonly ink?: PrintingInkType;
          readonly unit?: 'mm' | 'in';
      }
    | {
          readonly _tag: 'Custom';
          readonly unit: 'mm' | 'in';
          readonly size: SizeId | { readonly width: number; readonly height: number };
          readonly bleed: number;
          readonly spine: number;
          readonly margin?: number;
          readonly gutter?: number;
      };

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS_PER_UNIT = {
    pt: 1,
    in: 72,
    mm: 72 / 25.4,
    cm: 72 / 2.54,
} as const satisfies Record<PaperUnit, number>;

const PRINTING_SERVICE_IDS: readonly PrintingServiceId[] = ['lulu', 'kdp', 'officeworks', 'vistaprint_au', 'ctrlprint'];

const BINDING_TYPES: readonly PrintingBindingType[] = ['paperback', 'paperback_coil', 'paperback_wire', 'paperback_stitch', 'hardcover', 'hardcover_jacket'];

const PAPER_TYPES: readonly PrintingPaperType[] = ['cream', 'white', 'white_coated', 'white_coated_denser'];

const INK_TYPES: readonly PrintingInkType[] = ['bw', 'bw_premium', 'color', 'color_premium'];

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Literals(Struct.keys(POINTS_PER_UNIT));
const Orientation = Schema.Literals(['portrait', 'landscape', 'square']);
const ServiceId = Schema.Literals(PRINTING_SERVICE_IDS);
const BindingType = Schema.Literals(BINDING_TYPES);
const PaperType = Schema.Literals(PAPER_TYPES);
const InkType = Schema.Literals(INK_TYPES);
const PositiveFinite = Schema.Finite.check(Schema.isGreaterThan(0));
const NonNegativeFinite = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const PageBoxName = Schema.Literals(['MediaBox', 'CropBox', 'BleedBox', 'TrimBox', 'ArtBox']);

class PaperRect extends Schema.Opaque<PaperRect>()(
    Schema.Struct({
        x0: Schema.Finite,
        y0: Schema.Finite,
        x1: Schema.Finite,
        y1: Schema.Finite,
    }),
) {}

class PageBoxes extends Schema.Opaque<PageBoxes>()(
    Schema.Struct({
        media: PaperRect,
        crop: Schema.OptionFromUndefinedOr(PaperRect),
        bleed: Schema.OptionFromUndefinedOr(PaperRect),
        trim: Schema.OptionFromUndefinedOr(PaperRect),
        art: Schema.OptionFromUndefinedOr(PaperRect),
    }),
) {}

class PaperSeries extends Schema.Opaque<PaperSeries>()(
    Schema.Struct({
        slug: Schema.String,
        name: Schema.String,
        standard: Schema.String,
    }),
) {}

class SheetFit extends Schema.Opaque<SheetFit>()(
    Schema.Struct({
        columns: Schema.Int,
        rows: Schema.Int,
        count: Schema.Int,
        rotated: Schema.Boolean,
        usedAreaPt2: NonNegativeFinite,
        sheetAreaPt2: PositiveFinite,
        wasteRatio: NonNegativeFinite,
    }),
) {}

class SignaturePlan extends Schema.Opaque<SignaturePlan>()(
    Schema.Struct({
        pagesPerSignature: PositiveInt,
        requestedPages: PositiveInt,
        signatureCount: PositiveInt,
        totalPages: PositiveInt,
        blankPages: Schema.Int,
    }),
) {}

class BookRegion extends Schema.Opaque<BookRegion>()(
    Schema.Struct({
        x: Schema.Finite,
        y: Schema.Finite,
        width: NonNegativeFinite,
        height: NonNegativeFinite,
    }),
) {}

class BookLayout extends Schema.Opaque<BookLayout>()(
    Schema.Struct({
        unit: Schema.Literals(['mm', 'in']),
        interiorBleed: NonNegativeFinite,
        interiorMargin: NonNegativeFinite,
        interiorGutter: NonNegativeFinite,
        interiorSafeWidth: NonNegativeFinite,
        interiorSafeHeight: NonNegativeFinite,
        interiorTrimWidth: NonNegativeFinite,
        interiorTrimHeight: NonNegativeFinite,
        interiorTotalWidth: NonNegativeFinite,
        interiorTotalHeight: NonNegativeFinite,
        coverBleed: NonNegativeFinite,
        coverMargin: NonNegativeFinite,
        coverSpine: NonNegativeFinite,
        coverSpineMargin: NonNegativeFinite,
        coverFaceWidth: NonNegativeFinite,
        coverFaceHeight: NonNegativeFinite,
        coverSafeWidth: NonNegativeFinite,
        coverSafeHeight: NonNegativeFinite,
        coverTrimWidth: NonNegativeFinite,
        coverTrimHeight: NonNegativeFinite,
        coverTotalWidth: NonNegativeFinite,
        coverTotalHeight: NonNegativeFinite,
        coverBack: BookRegion,
        coverSpineRegion: BookRegion,
        coverFront: BookRegion,
        coverBarcode: BookRegion,
        depth: NonNegativeFinite,
        blankPages: Schema.Int,
        includesCover: Schema.Boolean,
        hasSpine: Schema.Boolean,
        hasSpineText: Schema.Boolean,
        hasFlaps: Schema.Boolean,
    }),
) {}

class ServiceSummary extends Schema.Opaque<ServiceSummary>()(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        countries: Schema.Array(Schema.String),
        quality: Schema.Finite,
        website: Schema.String,
        guide: Schema.String,
    }),
) {}

class Paper extends Schema.Class<Paper, { readonly brand: unique symbol }>('Paper')({
    slug: Schema.String,
    name: Schema.String,
    series: Schema.String,
    seriesName: Schema.String,
    standard: Schema.String,
    category: Schema.String,
    region: Schema.String,
    widthMm: PositiveFinite,
    heightMm: PositiveFinite,
    widthPt: PositiveFinite,
    heightPt: PositiveFinite,
    ratio: PositiveFinite,
    orientation: Orientation,
}) {
    // --- [SCHEMAS]

    static readonly Unit = Unit;
    static readonly Orientation = Orientation;
    static readonly PageBoxName = PageBoxName;
    static readonly Rect = PaperRect;
    static readonly PageBoxes = PageBoxes;
    static readonly Series = PaperSeries;
    static readonly SheetFit = SheetFit;
    static readonly SignaturePlan = SignaturePlan;
    static readonly BookRegion = BookRegion;
    static readonly BookLayout = BookLayout;
    static readonly ServiceSummary = ServiceSummary;
    static readonly ServiceId = ServiceId;
    static readonly BindingType = BindingType;
    static readonly PaperType = PaperType;
    static readonly InkType = InkType;

    // --- [UNITS]

    static readonly toPoints = (value: number, unit: PaperUnit): number => value * POINTS_PER_UNIT[unit];

    static readonly fromPoints = (points: number, unit: PaperUnit): number => points / POINTS_PER_UNIT[unit];

    static readonly convert = (value: number, from: PaperUnit, to: PaperUnit): number => (value * POINTS_PER_UNIT[from]) / POINTS_PER_UNIT[to];

    // --- [RECTANGLES]

    static readonly rect = (x0: number, y0: number, x1: number, y1: number): PaperRect =>
        PaperRect.make({
            x0: Math.min(x0, x1),
            y0: Math.min(y0, y1),
            x1: Math.max(x0, x1),
            y1: Math.max(y0, y1),
        });

    static readonly rectFromSize = (width: number, height: number, unit: PaperUnit = 'pt'): PaperRect => Paper.rect(0, 0, Paper.toPoints(width, unit), Paper.toPoints(height, unit));

    static readonly rectWidth = (rect: PaperRect): number => Math.max(0, rect.x1 - rect.x0);

    static readonly rectHeight = (rect: PaperRect): number => Math.max(0, rect.y1 - rect.y0);

    static readonly rectArea = (rect: PaperRect): number => Paper.rectWidth(rect) * Paper.rectHeight(rect);

    static readonly rectTuple = (rect: PaperRect): readonly [number, number, number, number] => [rect.x0, rect.y0, rect.x1, rect.y1];

    static readonly rectInset = (rect: PaperRect, amountPt: number): Result.Result<PaperRect, PdfError> =>
        Boolean.match(rect.x0 + amountPt < rect.x1 - amountPt && rect.y0 + amountPt < rect.y1 - amountPt, {
            onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: `inset ${amountPt}pt collapses rectangle ${Paper.rectWidth(rect)}x${Paper.rectHeight(rect)}pt` }, 'Paper.rectInset')()),
            onTrue: () => Result.succeed(PaperRect.make({ x0: rect.x0 + amountPt, y0: rect.y0 + amountPt, x1: rect.x1 - amountPt, y1: rect.y1 - amountPt })),
        });

    static readonly rectOutset = (rect: PaperRect, amountPt: number): PaperRect =>
        PaperRect.make({
            x0: rect.x0 - amountPt,
            y0: rect.y0 - amountPt,
            x1: rect.x1 + amountPt,
            y1: rect.y1 + amountPt,
        });

    static readonly rectContains = (outer: PaperRect, inner: PaperRect, tolerancePt = 0.01): boolean => inner.x0 + tolerancePt >= outer.x0 && inner.y0 + tolerancePt >= outer.y0 && inner.x1 - tolerancePt <= outer.x1 && inner.y1 - tolerancePt <= outer.y1;

    static readonly rectOrientation = (rect: PaperRect): Paper['orientation'] => classifyOrientation(Paper.rectWidth(rect), Paper.rectHeight(rect));

    // --- [CATALOG]

    static readonly lookup = (nameOrSlug: string): Option.Option<Paper> => Option.fromNullishOr(get(nameOrSlug)).pipe(Option.map(fromGuideSize));

    static readonly allFormats = (): readonly Paper[] => all().map(fromGuideSize);

    static readonly series = (slug: string): readonly Paper[] => series(slug).map(fromGuideSize);

    static readonly allSeries = (): readonly PaperSeries[] =>
        seriesList().map((entry) =>
            PaperSeries.make({
                slug: entry.slug,
                name: entry.name,
                standard: entry.standard,
            }),
        );

    static readonly matchSize = (width: number, height: number, options?: { readonly unit?: PaperUnit; readonly limit?: number }): readonly { readonly paper: Paper; readonly diffMm: number; readonly rotated: boolean }[] =>
        find(width, height, {
            ...(options?.unit === undefined ? {} : { unit: options.unit }),
            ...(options?.limit === undefined ? {} : { limit: options.limit }),
        }).map((entry) => ({
            paper: fromGuideSize(entry.size),
            diffMm: entry.diffMm,
            rotated: entry.rotated,
        }));

    // --- [BOXES]

    static readonly resolveBoxes = (options: {
        readonly mediaWidthPt: number;
        readonly mediaHeightPt: number;
        readonly bleedPt?: number;
        readonly trimBox?: PaperRect;
        readonly bleedBox?: PaperRect;
        readonly artBox?: PaperRect;
        readonly cropBox?: PaperRect;
        readonly userUnit?: number;
        readonly conformance?: boolean | string;
    }): Result.Result<{ readonly boxes: PageBoxes; readonly dictionaryFragment: string }, PdfError> => computePrintBoxes(options);

    static readonly printerMarks = (
        trim: PaperRect,
        media: PaperRect,
        options?: {
            readonly crop?: boolean;
            readonly registration?: boolean;
            readonly lengthPt?: number;
            readonly offsetPt?: number;
            readonly weightPt?: number;
            readonly colourBars?: boolean | { readonly tints?: boolean; readonly sizePt?: number };
            readonly registrationColour?: boolean;
            readonly artifact?: boolean;
        },
    ): Result.Result<string, PdfError> => buildMarks(trim, media, options);

    // --- [IMPOSITION]

    static readonly fitOnSheet = (trim: PaperRect, sheet: PaperRect, options?: { readonly bleedPt?: number; readonly gutterPt?: number; readonly marginPt?: number; readonly allowRotate?: boolean }): Result.Result<SheetFit, PdfError> => computeSheetFit(trim, sheet, options);

    static readonly signaturePlan = (pageCount: number, pagesPerSignature = 16): Result.Result<SignaturePlan, PdfError> => computeSignaturePlan(pageCount, pagesPerSignature);

    // --- [BOOKBINDING]

    static readonly services = (country?: string): readonly ServiceSummary[] => list_services(country).map(toServiceSummary);

    static readonly serviceInfo = (id: PrintingServiceId): ServiceSummary => toServiceSummary(get_service(id));

    static readonly bookCover = (request: BookCoverRequest): Result.Result<BookLayout, PdfError> => computeBookCover(request);

    // --- [MEASUREMENTS]

    pixelsAtDpi(dpi: number): readonly [number, number] {
        return [Math.round((this.widthPt / 72) * dpi), Math.round((this.heightPt / 72) * dpi)];
    }

    weightGrams(gsm: number): number {
        return (this.widthMm / 1000) * (this.heightMm / 1000) * gsm;
    }

    toRect(): PaperRect {
        return Paper.rect(0, 0, this.widthPt, this.heightPt);
    }

    rotated(): Paper {
        return Paper.make({
            slug: this.slug,
            name: this.name,
            series: this.series,
            seriesName: this.seriesName,
            standard: this.standard,
            category: this.category,
            region: this.region,
            widthMm: this.heightMm,
            heightMm: this.widthMm,
            widthPt: this.heightPt,
            heightPt: this.widthPt,
            ratio: this.heightPt / this.widthPt,
            orientation: classifyOrientation(this.heightPt, this.widthPt),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const classifyOrientation = (width: number, height: number): Paper['orientation'] =>
    Match.value(Math.sign(width - height)).pipe(
        Match.when(-1, () => 'portrait' as const),
        Match.when(1, () => 'landscape' as const),
        Match.orElse(() => 'square' as const),
    );

const fromGuideSize = (size: PaperSize): Paper =>
    Paper.make({
        slug: size.slug,
        name: size.name,
        series: size.series,
        seriesName: size.series_name,
        standard: size.std,
        category: size.cat,
        region: size.region,
        widthMm: size.widthMm,
        heightMm: size.heightMm,
        widthPt: size.widthPt,
        heightPt: size.heightPt,
        ratio: size.ratio,
        orientation: classifyOrientation(size.widthPt, size.heightPt),
    });

const toNativePageBox = (rect: PaperRect): PageBox => [rect.x0, rect.y0, rect.x1, rect.y1];

const toServiceSummary = (service: ServicePublic): ServiceSummary =>
    ServiceSummary.make({
        id: service.id,
        name: service.name,
        countries: service.countries ?? [],
        quality: service.quality,
        website: service.url_website,
        guide: service.url_guide,
    });

const toPrintingUnit = (unit: 'mm' | 'in'): UnitType =>
    Match.value(unit).pipe(
        Match.when('in', () => 'inch' as const),
        Match.when('mm', () => 'mm' as const),
        Match.exhaustive,
    );

const fromPrintingUnit = (unit: UnitType): 'mm' | 'in' =>
    Match.value(unit).pipe(
        Match.when('inch', () => 'in' as const),
        Match.when('mm', () => 'mm' as const),
        Match.exhaustive,
    );

const toBookRegion = (region: Region<number>): BookRegion =>
    BookRegion.make({
        x: region.x,
        y: region.y,
        width: Math.max(0, region.w),
        height: Math.max(0, region.h),
    });

const toBookLayout = (result: GetDimensionsResult<number>): BookLayout =>
    BookLayout.make({
        unit: fromPrintingUnit(result.unit),
        interiorBleed: Math.max(0, result.interior_bleed),
        interiorMargin: Math.max(0, result.interior_margin),
        interiorGutter: Math.max(0, result.interior_gutter),
        interiorSafeWidth: Math.max(0, result.interior_safe_width),
        interiorSafeHeight: Math.max(0, result.interior_safe_height),
        interiorTrimWidth: Math.max(0, result.interior_trim_width),
        interiorTrimHeight: Math.max(0, result.interior_trim_height),
        interiorTotalWidth: Math.max(0, result.interior_total_width),
        interiorTotalHeight: Math.max(0, result.interior_total_height),
        coverBleed: Math.max(0, result.cover_bleed),
        coverMargin: Math.max(0, result.cover_margin),
        coverSpine: Math.max(0, result.cover_spine),
        coverSpineMargin: Math.max(0, result.cover_spine_margin),
        coverFaceWidth: Math.max(0, result.cover_face_width),
        coverFaceHeight: Math.max(0, result.cover_face_height),
        coverSafeWidth: Math.max(0, result.cover_safe_width),
        coverSafeHeight: Math.max(0, result.cover_safe_height),
        coverTrimWidth: Math.max(0, result.cover_trim_width),
        coverTrimHeight: Math.max(0, result.cover_trim_height),
        coverTotalWidth: Math.max(0, result.cover_total_width),
        coverTotalHeight: Math.max(0, result.cover_total_height),
        coverBack: toBookRegion(result.cover_region_back),
        coverSpineRegion: toBookRegion(result.cover_region_spine),
        coverFront: toBookRegion(result.cover_region_front),
        coverBarcode: toBookRegion(result.cover_region_barcode),
        depth: Math.max(0, result.depth),
        blankPages: result.interior_blank_pages,
        includesCover: result.interior_includes_cover,
        hasSpine: result.cover_has_spine,
        hasSpineText: result.cover_has_spine_text,
        hasFlaps: result.cover_has_flaps,
    });

const computePrintBoxes = (options: {
    readonly mediaWidthPt: number;
    readonly mediaHeightPt: number;
    readonly bleedPt?: number;
    readonly trimBox?: PaperRect;
    readonly bleedBox?: PaperRect;
    readonly artBox?: PaperRect;
    readonly cropBox?: PaperRect;
    readonly userUnit?: number;
    readonly conformance?: boolean | string;
}): Result.Result<{ readonly boxes: PageBoxes; readonly dictionaryFragment: string }, PdfError> => {
    const printOptions: PrintOptions = {
        ...(options.bleedPt === undefined ? {} : { bleed: options.bleedPt }),
        ...(options.trimBox === undefined ? {} : { trimBox: toNativePageBox(options.trimBox) }),
        ...(options.bleedBox === undefined ? {} : { bleedBox: toNativePageBox(options.bleedBox) }),
        ...(options.artBox === undefined ? {} : { artBox: toNativePageBox(options.artBox) }),
        ...(options.cropBox === undefined ? {} : { cropBox: toNativePageBox(options.cropBox) }),
        ...(options.userUnit === undefined ? {} : { userUnit: options.userUnit }),
    };
    return Result.try({
        try: () => {
            validatePrintOptions(printOptions, options.mediaWidthPt, options.mediaHeightPt, options.conformance);
            const resolved = resolvePrintBoxes(printOptions, options.mediaWidthPt, options.mediaHeightPt);
            const media = Paper.rect(0, 0, options.mediaWidthPt, options.mediaHeightPt);
            const trim = Option.fromNullishOr(resolved.trim).pipe(Option.map(([x0, y0, x1, y1]) => Paper.rect(x0, y0, x1, y1)));
            const bleed = Option.fromUndefinedOr(options.bleedBox).pipe(Option.orElse(() => Option.fromUndefinedOr(options.bleedPt).pipe(Option.as(media))));
            return {
                boxes: PageBoxes.make({
                    media,
                    crop: Option.fromUndefinedOr(options.cropBox),
                    bleed,
                    trim,
                    art: Option.fromUndefinedOr(options.artBox),
                }),
                dictionaryFragment: resolved.boxesStr,
            };
        },
        catch: PdfError.of({ _tag: 'Geometry', detail: 'invalid print page box specification' }, 'Paper.resolveBoxes'),
    });
};

const buildMarks = (
    trim: PaperRect,
    media: PaperRect,
    options?: {
        readonly crop?: boolean;
        readonly registration?: boolean;
        readonly lengthPt?: number;
        readonly offsetPt?: number;
        readonly weightPt?: number;
        readonly colourBars?: boolean | { readonly tints?: boolean; readonly sizePt?: number };
        readonly registrationColour?: boolean;
        readonly artifact?: boolean;
    },
): Result.Result<string, PdfError> =>
    Result.try({
        try: () => {
            const colourBars = Match.value(options?.colourBars).pipe(
                Match.when(undefined, () => undefined),
                Match.when(Match.boolean, (flag) => flag),
                Match.orElse((bars) => ({
                    ...(bars.tints === undefined ? {} : { tints: bars.tints }),
                    ...(bars.sizePt === undefined ? {} : { size: bars.sizePt }),
                })),
            );
            const marks: PrinterMarksOptions = {
                ...(options?.crop === undefined ? {} : { crop: options.crop }),
                ...(options?.registration === undefined ? {} : { registration: options.registration }),
                ...(options?.lengthPt === undefined ? {} : { length: options.lengthPt }),
                ...(options?.offsetPt === undefined ? {} : { offset: options.offsetPt }),
                ...(options?.weightPt === undefined ? {} : { weight: options.weightPt }),
                ...(colourBars === undefined ? {} : { colourBars }),
            };
            return buildPrinterMarksOps(toNativePageBox(trim), Paper.rectWidth(media), Paper.rectHeight(media), marks, options?.registrationColour, options?.artifact);
        },
        catch: PdfError.of({ _tag: 'Geometry', detail: 'failed to build printer marks operators' }, 'Paper.printerMarks'),
    });

const fitOrientation = (spec: { readonly cellW: number; readonly cellH: number; readonly usableW: number; readonly usableH: number; readonly gutterPt: number; readonly sheetAreaPt2: number; readonly trimAreaPt2: number; readonly rotated: boolean }): SheetFit => {
    const columns = Math.max(0, Math.floor((spec.usableW + spec.gutterPt) / (spec.cellW + spec.gutterPt)));
    const rows = Math.max(0, Math.floor((spec.usableH + spec.gutterPt) / (spec.cellH + spec.gutterPt)));
    const count = columns * rows;
    const usedAreaPt2 = count * spec.trimAreaPt2;
    return SheetFit.make({
        columns,
        rows,
        count,
        rotated: spec.rotated,
        usedAreaPt2,
        sheetAreaPt2: spec.sheetAreaPt2,
        wasteRatio: Math.max(0, 1 - usedAreaPt2 / spec.sheetAreaPt2),
    });
};

const computeSheetFit = (trim: PaperRect, sheet: PaperRect, options?: { readonly bleedPt?: number; readonly gutterPt?: number; readonly marginPt?: number; readonly allowRotate?: boolean }): Result.Result<SheetFit, PdfError> => {
    const bleedPt = options?.bleedPt ?? 0;
    const gutterPt = options?.gutterPt ?? 0;
    const marginPt = options?.marginPt ?? 0;
    const allowRotate = options?.allowRotate ?? true;
    const trimW = Paper.rectWidth(trim);
    const trimH = Paper.rectHeight(trim);
    const sheetW = Paper.rectWidth(sheet);
    const sheetH = Paper.rectHeight(sheet);
    const usableW = sheetW - 2 * marginPt;
    const usableH = sheetH - 2 * marginPt;
    const valid = trimW > 0 && trimH > 0 && sheetW > 0 && sheetH > 0 && usableW > 0 && usableH > 0 && bleedPt >= 0 && gutterPt >= 0 && marginPt >= 0;
    return Boolean.match(valid, {
        onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: 'sheet fit requires positive trim and usable sheet dimensions' }, 'Paper.fitOnSheet')()),
        onTrue: () => {
            const cellW = trimW + 2 * bleedPt;
            const cellH = trimH + 2 * bleedPt;
            const sheetAreaPt2 = sheetW * sheetH;
            const trimAreaPt2 = trimW * trimH;
            const upright = fitOrientation({ cellW, cellH, usableW, usableH, gutterPt, sheetAreaPt2, trimAreaPt2, rotated: false });
            const candidates = Boolean.match(allowRotate, {
                onFalse: () => [upright],
                onTrue: () => [upright, fitOrientation({ cellW: cellH, cellH: cellW, usableW, usableH, gutterPt, sheetAreaPt2, trimAreaPt2, rotated: true })],
            });
            return Result.succeed(Array.reduce(candidates, upright, (best, next) => Boolean.match(next.count > best.count, { onTrue: () => next, onFalse: () => best })));
        },
    });
};

const computeSignaturePlan = (pageCount: number, pagesPerSignature: number): Result.Result<SignaturePlan, PdfError> => {
    const valid = Number.isInteger(pageCount) && pageCount > 0 && Number.isInteger(pagesPerSignature) && pagesPerSignature >= 4 && pagesPerSignature % 4 === 0;
    return Boolean.match(valid, {
        onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: 'signature plan requires positive integer page count and signature multiple of 4' }, 'Paper.signaturePlan')()),
        onTrue: () => {
            const signatureCount = Math.ceil(pageCount / pagesPerSignature);
            const totalPages = signatureCount * pagesPerSignature;
            return Result.succeed(
                SignaturePlan.make({
                    pagesPerSignature,
                    requestedPages: pageCount,
                    signatureCount,
                    totalPages,
                    blankPages: totalPages - pageCount,
                }),
            );
        },
    });
};

const computeBookCover = (request: BookCoverRequest): Result.Result<BookLayout, PdfError> =>
    Result.try({
        try: () =>
            Match.value(request).pipe(
                Match.tagsExhaustive({
                    Service: (spec) => {
                        const service = get_service(spec.service);
                        const size: SizeId | CustomSize = Match.value(spec.size).pipe(
                            Match.when(Match.string, (sizeId) => sizeId),
                            Match.orElse((custom) => ({ width: custom.width, height: custom.height, unit: toPrintingUnit(custom.unit) })),
                        );
                        return toBookLayout(
                            service.get_dimensions({
                                size,
                                pages: spec.pages,
                                binding_type: spec.binding,
                                ...(spec.paper === undefined ? {} : { paper_type: spec.paper }),
                                ...(spec.ink === undefined ? {} : { ink_type: spec.ink }),
                                ...(spec.unit === undefined ? {} : { unit: toPrintingUnit(spec.unit) }),
                                numbers: 'number',
                            }),
                        );
                    },
                    Custom: (spec) =>
                        toBookLayout(
                            get_custom_dimensions({
                                unit: toPrintingUnit(spec.unit),
                                size: spec.size,
                                bleed: spec.bleed,
                                spine: spec.spine,
                                ...(spec.margin === undefined ? {} : { margin: spec.margin }),
                                ...(spec.gutter === undefined ? {} : { gutter: spec.gutter }),
                                numbers: 'number',
                            }),
                        ),
                }),
            ),
        catch: PdfError.of({ _tag: 'Geometry', detail: 'failed to compute print book cover dimensions' }, 'Paper.bookCover'),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paper };
