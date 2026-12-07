import { Array, Boolean, type Brand, Match, Option, Result, Schema, Struct } from 'effect';
import { all, find, type FindOptions, get, type PaperSize, series, seriesList } from 'papersizes-guide';
import { buildPrinterMarksOps, type PageBox, type PrinterMarksOptions, type PrintOptions, resolvePrintBoxes, validatePrintOptions } from 'pdfnative';
import { type BindingTypeId, type CustomSize, get_common_sizes, get_custom_dimensions, get_service, type GetDimensionsResult, type InkTypeId, list_services, type PaperTypeId, type Region, type ServicePublic, type SizeId, type UnitType } from 'printing-services';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type PaperUnit = keyof typeof POINTS_PER_UNIT;
type PrintingServiceId = Parameters<typeof get_service>[0];

type BookCoverRequest =
    | {
          readonly _tag: 'Service';
          readonly service: PrintingServiceId;
          readonly size: SizeId | { readonly width: number; readonly height: number; readonly unit: 'mm' | 'in' };
          readonly pages: number;
          readonly binding: BindingTypeId;
          readonly paper?: PaperTypeId;
          readonly ink?: InkTypeId;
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

interface ServiceOptionsQuery {
    readonly unit?: 'mm' | 'in';
    readonly binding?: BindingTypeId;
    readonly paper?: PaperTypeId;
    readonly ink?: InkTypeId;
    readonly pages?: number;
    readonly size?: SizeId;
    readonly includeInvalid?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS_PER_UNIT = { pt: 1, in: 72, mm: 72 / 25.4, cm: 72 / 2.54 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Literals(Struct.keys(POINTS_PER_UNIT));
const Orientation = Schema.Literals(['portrait', 'landscape', 'square']);
const PositiveFinite = Schema.Finite.check(Schema.isGreaterThan(0));

class PaperRect extends Schema.Class<PaperRect, Brand.Brand<'PaperRect'>>('PaperRect')({
    x0: Schema.Finite,
    y0: Schema.Finite,
    x1: Schema.Finite,
    y1: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly fromBounds = (x0: number, y0: number, x1: number, y1: number): PaperRect => PaperRect.make({ x0: Math.min(x0, x1), y0: Math.min(y0, y1), x1: Math.max(x0, x1), y1: Math.max(y0, y1) });

    static readonly fromSize = (width: number, height: number, unit: PaperUnit = 'pt'): PaperRect => PaperRect.fromBounds(0, 0, Paper.toPoints(width, unit), Paper.toPoints(height, unit));

    // --- [MEASUREMENTS]

    get width(): number {
        return Math.max(0, this.x1 - this.x0);
    }

    get height(): number {
        return Math.max(0, this.y1 - this.y0);
    }

    get area(): number {
        return this.width * this.height;
    }

    get orientation(): Paper['orientation'] {
        return classifyOrientation(this.width, this.height);
    }

    toTuple(): PageBox {
        return [this.x0, this.y0, this.x1, this.y1];
    }

    contains(inner: PaperRect, tolerancePoints = 0.01): boolean {
        return inner.x0 + tolerancePoints >= this.x0 && inner.y0 + tolerancePoints >= this.y0 && inner.x1 - tolerancePoints <= this.x1 && inner.y1 - tolerancePoints <= this.y1;
    }

    // --- [TRANSITIONS]

    inset(amountPoints: number): Result.Result<PaperRect, PdfError> {
        return Boolean.match(this.x0 + amountPoints < this.x1 - amountPoints && this.y0 + amountPoints < this.y1 - amountPoints, {
            onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: `inset ${amountPoints}pt collapses rectangle ${this.width}x${this.height}pt` }, 'PaperRect.inset')()),
            onTrue: () => Result.succeed(PaperRect.make({ x0: this.x0 + amountPoints, y0: this.y0 + amountPoints, x1: this.x1 - amountPoints, y1: this.y1 - amountPoints })),
        });
    }

    outset(amountPoints: number): PaperRect {
        return PaperRect.make({ x0: this.x0 - amountPoints, y0: this.y0 - amountPoints, x1: this.x1 + amountPoints, y1: this.y1 + amountPoints });
    }
}

class PageBoxes extends Schema.Opaque<PageBoxes>()(
    Schema.Struct({
        media: PaperRect,
        crop: Schema.OptionFromUndefinedOr(PaperRect),
        bleed: Schema.OptionFromUndefinedOr(PaperRect),
        trim: Schema.OptionFromUndefinedOr(PaperRect),
        art: Schema.OptionFromUndefinedOr(PaperRect),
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
    aliases: Schema.Array(Schema.String),
    widthMm: PositiveFinite,
    heightMm: PositiveFinite,
    widthPoints: PositiveFinite,
    heightPoints: PositiveFinite,
    diagonalMm: PositiveFinite,
    ratio: PositiveFinite,
    ratioLabel: Schema.String,
    orientation: Orientation,
}) {
    // --- [SCHEMAS]

    static readonly Unit = Unit;
    static readonly Rect = PaperRect;
    static readonly PageBoxes = PageBoxes;

    // --- [UNITS]

    static readonly toPoints = (value: number, unit: PaperUnit): number => value * POINTS_PER_UNIT[unit];
    static readonly fromPoints = (points: number, unit: PaperUnit): number => points / POINTS_PER_UNIT[unit];
    static readonly convert = (value: number, from: PaperUnit, to: PaperUnit): number => (value * POINTS_PER_UNIT[from]) / POINTS_PER_UNIT[to];

    // --- [CATALOG]

    static readonly lookup = (nameOrSlug: string): Option.Option<Paper> => Option.fromNullishOr(get(nameOrSlug)).pipe(Option.map(fromGuideSize));
    static readonly allFormats = (): readonly Paper[] => all().map(fromGuideSize);
    static readonly series = (slug: string): readonly Paper[] => series(slug).map(fromGuideSize);
    static readonly allSeries = () => seriesList().map(({ slug, name, standard }) => ({ slug, name, standard }));

    static readonly matchSize = (width: number, height: number, options?: FindOptions) => find(width, height, options).map(({ size, diffMm, rotated }) => ({ paper: fromGuideSize(size), differenceMm: diffMm, rotated }));

    // --- [BOXES]

    static readonly resolveBoxes = (options: {
        readonly mediaWidthPoints: number;
        readonly mediaHeightPoints: number;
        readonly bleedPoints?: number;
        readonly trimBox?: PaperRect;
        readonly bleedBox?: PaperRect;
        readonly artBox?: PaperRect;
        readonly cropBox?: PaperRect;
        readonly userUnit?: number;
        readonly conformance?: boolean | string;
    }) => {
        const printOptions: PrintOptions = {
            ...(options.bleedPoints === undefined ? {} : { bleed: options.bleedPoints }),
            ...(options.trimBox === undefined ? {} : { trimBox: options.trimBox.toTuple() }),
            ...(options.bleedBox === undefined ? {} : { bleedBox: options.bleedBox.toTuple() }),
            ...(options.artBox === undefined ? {} : { artBox: options.artBox.toTuple() }),
            ...(options.cropBox === undefined ? {} : { cropBox: options.cropBox.toTuple() }),
            ...(options.userUnit === undefined ? {} : { userUnit: options.userUnit }),
        };
        return Result.try({
            try: () => {
                validatePrintOptions(printOptions, options.mediaWidthPoints, options.mediaHeightPoints, options.conformance);
                const resolved = resolvePrintBoxes(printOptions, options.mediaWidthPoints, options.mediaHeightPoints);
                const media = PaperRect.fromBounds(0, 0, options.mediaWidthPoints, options.mediaHeightPoints);
                const trim = Option.fromNullishOr(resolved.trim).pipe(Option.map(([x0, y0, x1, y1]) => PaperRect.fromBounds(x0, y0, x1, y1)));
                const bleed = Option.fromUndefinedOr(options.bleedBox).pipe(Option.orElse(() => Option.fromUndefinedOr(options.bleedPoints).pipe(Option.as(media))));
                return {
                    boxes: PageBoxes.make({ media, crop: Option.fromUndefinedOr(options.cropBox), bleed, trim, art: Option.fromUndefinedOr(options.artBox) }),
                    dictionaryFragment: resolved.boxesStr,
                };
            },
            catch: PdfError.of({ _tag: 'Geometry', detail: 'invalid print page box specification' }, 'Paper.resolveBoxes'),
        });
    };

    static readonly printerMarks = (trim: PaperRect, media: PaperRect, options?: PrinterMarksOptions & { readonly registrationColour?: boolean; readonly artifact?: boolean }) => {
        const { registrationColour, artifact, ...marks } = options ?? {};
        return Result.try({
            try: () => buildPrinterMarksOps(trim.toTuple(), media.width, media.height, marks, registrationColour, artifact),
            catch: PdfError.of({ _tag: 'Geometry', detail: 'failed to build printer marks operators' }, 'Paper.printerMarks'),
        });
    };

    // --- [IMPOSITION]

    static readonly fitOnSheet = (trim: PaperRect, sheet: PaperRect, options?: { readonly bleedPoints?: number; readonly gutterPoints?: number; readonly marginPoints?: number; readonly allowRotate?: boolean }) => {
        const bleedPoints = options?.bleedPoints ?? 0;
        const gutterPoints = options?.gutterPoints ?? 0;
        const marginPoints = options?.marginPoints ?? 0;
        const usableWidth = sheet.width - 2 * marginPoints;
        const usableHeight = sheet.height - 2 * marginPoints;
        const valid = trim.width > 0 && trim.height > 0 && usableWidth > 0 && usableHeight > 0 && bleedPoints >= 0 && gutterPoints >= 0 && marginPoints >= 0;
        return Boolean.match(valid, {
            onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: 'sheet fit requires positive trim and usable sheet dimensions' }, 'Paper.fitOnSheet')()),
            onTrue: () => {
                const cellWidth = trim.width + 2 * bleedPoints;
                const cellHeight = trim.height + 2 * bleedPoints;
                const upright = fitOrientation({ cellWidth, cellHeight, usableWidth, usableHeight, gutterPoints, sheetAreaSquarePoints: sheet.area, trimAreaSquarePoints: trim.area, rotated: false });
                const candidates = options?.allowRotate === false ? [upright] : [upright, fitOrientation({ cellWidth: cellHeight, cellHeight: cellWidth, usableWidth, usableHeight, gutterPoints, sheetAreaSquarePoints: sheet.area, trimAreaSquarePoints: trim.area, rotated: true })];
                return Result.succeed(Array.reduce(candidates, upright, (best, next) => (next.count > best.count ? next : best)));
            },
        });
    };

    static readonly signaturePlan = (pageCount: number, pagesPerSignature = 16) =>
        Boolean.match(Number.isInteger(pageCount) && pageCount > 0 && Number.isInteger(pagesPerSignature) && pagesPerSignature >= 4 && pagesPerSignature % 4 === 0, {
            onFalse: () => Result.fail(PdfError.of({ _tag: 'Geometry', detail: 'signature plan requires positive integer page count and signature multiple of 4' }, 'Paper.signaturePlan')()),
            onTrue: () => {
                const signatureCount = Math.ceil(pageCount / pagesPerSignature);
                const totalPages = signatureCount * pagesPerSignature;
                return Result.succeed({ pagesPerSignature, requestedPages: pageCount, signatureCount, totalPages, blankPages: totalPages - pageCount });
            },
        });

    // --- [BOOKBINDING]

    static readonly commonSizes = (unit?: 'mm' | 'in') => get_common_sizes({ ...(unit === undefined ? {} : { unit: toPrintingUnit(unit) }), numbers: 'number' }).map(({ id, name, width, height, unit: sizeUnit }) => ({ id, name, width, height, unit: fromPrintingUnit(sizeUnit) }));
    static readonly services = (country?: string) => list_services(country).map(toServiceSummary);
    static readonly serviceInfo = (id: PrintingServiceId) => toServiceSummary(get_service(id));

    static readonly serviceOptions = (id: PrintingServiceId, query?: ServiceOptionsQuery) => {
        const service = get_service(id);
        const includeAll = query?.includeInvalid ?? false;
        return {
            id: service.id,
            name: service.name,
            pricing: service.url_pricing,
            requirements: {
                interiorRequiresBinding: service.interior_calc_requires_binding,
                coverRequiresBinding: service.cover_calc_requires_binding,
                coverRequiresPaper: service.cover_calc_requires_paper,
                coverRequiresInk: service.cover_calc_requires_ink,
            },
            sizes: service
                .get_sizes({
                    ...(query?.binding === undefined ? {} : { binding_type: query.binding }),
                    ...(query?.unit === undefined ? {} : { unit: toPrintingUnit(query.unit) }),
                    all: includeAll,
                    numbers: 'number',
                })
                .map(({ id: sizeId, name, expense, width, height, unit: sizeUnit, valid }) => ({ id: sizeId, name, expense, width, height, unit: fromPrintingUnit(sizeUnit), valid })),
            bindings: service.get_binding_types({
                ...(query?.pages === undefined ? {} : { pages: query.pages }),
                ...(query?.size === undefined ? {} : { size: query.size }),
                ...(query?.paper === undefined ? {} : { paper_type: query.paper }),
                ...(query?.ink === undefined ? {} : { ink_type: query.ink }),
                all: includeAll,
            }),
            papers: service.get_paper_types({
                ...(query?.binding === undefined ? {} : { binding_type: query.binding }),
                ...(query?.ink === undefined ? {} : { ink_type: query.ink }),
                all: includeAll,
            }),
            inks: service.get_ink_types({
                ...(query?.binding === undefined ? {} : { binding_type: query.binding }),
                ...(query?.paper === undefined ? {} : { paper_type: query.paper }),
                all: includeAll,
            }),
            covers: service.get_cover_types({ all: includeAll }),
        };
    };

    static readonly bookCover = (request: BookCoverRequest) =>
        Result.try({
            try: () =>
                Match.value(request).pipe(
                    Match.tagsExhaustive({
                        Service: ({ service, size, pages, binding, paper, ink, unit }) => {
                            const resolvedSize: SizeId | CustomSize = Match.value(size).pipe(
                                Match.when(Match.string, (sizeId) => sizeId),
                                Match.orElse((custom) => ({ width: custom.width, height: custom.height, unit: toPrintingUnit(custom.unit) })),
                            );
                            return toBookLayout(
                                get_service(service).get_dimensions({
                                    size: resolvedSize,
                                    pages,
                                    binding_type: binding,
                                    ...(paper === undefined ? {} : { paper_type: paper }),
                                    ...(ink === undefined ? {} : { ink_type: ink }),
                                    ...(unit === undefined ? {} : { unit: toPrintingUnit(unit) }),
                                    numbers: 'number',
                                }),
                            );
                        },
                        Custom: ({ unit, size, bleed, spine, margin, gutter }) =>
                            toBookLayout(
                                get_custom_dimensions({
                                    unit: toPrintingUnit(unit),
                                    size,
                                    bleed,
                                    spine,
                                    ...(margin === undefined ? {} : { margin }),
                                    ...(gutter === undefined ? {} : { gutter }),
                                    numbers: 'number',
                                }),
                            ),
                    }),
                ),
            catch: PdfError.of({ _tag: 'Geometry', detail: 'failed to compute print book cover dimensions' }, 'Paper.bookCover'),
        });

    // --- [MEASUREMENTS]

    pixelsAtDpi(dpi: number): readonly [number, number] {
        return [Math.round((this.widthPoints / 72) * dpi), Math.round((this.heightPoints / 72) * dpi)];
    }

    weightGrams(gsm: number): number {
        return (this.widthMm / 1000) * (this.heightMm / 1000) * gsm;
    }

    toRect(): PaperRect {
        return PaperRect.fromBounds(0, 0, this.widthPoints, this.heightPoints);
    }

    rotated(): Paper {
        return Paper.make({
            ...this,
            widthMm: this.heightMm,
            heightMm: this.widthMm,
            widthPoints: this.heightPoints,
            heightPoints: this.widthPoints,
            ratio: this.heightPoints / this.widthPoints,
            orientation: classifyOrientation(this.heightPoints, this.widthPoints),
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
        aliases: size.aliases,
        widthMm: size.widthMm,
        heightMm: size.heightMm,
        widthPoints: size.widthPt,
        heightPoints: size.heightPt,
        diagonalMm: size.diagonalMm,
        ratio: size.ratio,
        ratioLabel: size.ratioLabel,
        orientation: classifyOrientation(size.widthPt, size.heightPt),
    });

const toServiceSummary = ({ id, name, countries, quality, url_website, url_guide, url_pricing }: ServicePublic) => ({ id, name, countries: countries ?? [], quality, website: url_website, guide: url_guide, pricing: url_pricing });
const toPrintingUnit = (unit: 'mm' | 'in'): UnitType => (unit === 'in' ? 'inch' : 'mm');
const fromPrintingUnit = (unit: UnitType): 'mm' | 'in' => (unit === 'inch' ? 'in' : 'mm');
const toBookRegion = ({ x, y, w, h }: Region<number>) => ({ x, y, width: Math.max(0, w), height: Math.max(0, h) });

const toBookLayout = (result: GetDimensionsResult<number>) => ({
    unit: fromPrintingUnit(result.unit),
    depth: Math.max(0, result.depth),
    interior: {
        bleed: Math.max(0, result.interior_bleed),
        margin: Math.max(0, result.interior_margin),
        gutter: Math.max(0, result.interior_gutter),
        safeWidth: Math.max(0, result.interior_safe_width),
        safeHeight: Math.max(0, result.interior_safe_height),
        trimWidth: Math.max(0, result.interior_trim_width),
        trimHeight: Math.max(0, result.interior_trim_height),
        totalWidth: Math.max(0, result.interior_total_width),
        totalHeight: Math.max(0, result.interior_total_height),
        blankPages: result.interior_blank_pages,
        includesCover: result.interior_includes_cover,
    },
    cover: {
        bleed: Math.max(0, result.cover_bleed),
        margin: Math.max(0, result.cover_margin),
        spine: Math.max(0, result.cover_spine),
        spineMargin: Math.max(0, result.cover_spine_margin),
        faceWidth: Math.max(0, result.cover_face_width),
        faceHeight: Math.max(0, result.cover_face_height),
        safeWidth: Math.max(0, result.cover_safe_width),
        safeHeight: Math.max(0, result.cover_safe_height),
        trimWidth: Math.max(0, result.cover_trim_width),
        trimHeight: Math.max(0, result.cover_trim_height),
        totalWidth: Math.max(0, result.cover_total_width),
        totalHeight: Math.max(0, result.cover_total_height),
        back: toBookRegion(result.cover_region_back),
        spineRegion: toBookRegion(result.cover_region_spine),
        front: toBookRegion(result.cover_region_front),
        barcode: toBookRegion(result.cover_region_barcode),
        hasSpine: result.cover_has_spine,
        hasSpineText: result.cover_has_spine_text,
        hasFlaps: result.cover_has_flaps,
    },
});

const fitOrientation = (spec: { readonly cellWidth: number; readonly cellHeight: number; readonly usableWidth: number; readonly usableHeight: number; readonly gutterPoints: number; readonly sheetAreaSquarePoints: number; readonly trimAreaSquarePoints: number; readonly rotated: boolean }) => {
    const columns = Math.max(0, Math.floor((spec.usableWidth + spec.gutterPoints) / (spec.cellWidth + spec.gutterPoints)));
    const rows = Math.max(0, Math.floor((spec.usableHeight + spec.gutterPoints) / (spec.cellHeight + spec.gutterPoints)));
    const count = columns * rows;
    const usedAreaSquarePoints = count * spec.trimAreaSquarePoints;
    return { columns, rows, count, rotated: spec.rotated, usedAreaSquarePoints, sheetAreaSquarePoints: spec.sheetAreaSquarePoints, wasteRatio: Math.max(0, 1 - usedAreaSquarePoints / spec.sheetAreaSquarePoints) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paper };
