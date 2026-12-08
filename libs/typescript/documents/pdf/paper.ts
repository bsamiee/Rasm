import { Array, Match, Number, Order, Result, Schema } from 'effect';
import type { FindOptions } from 'papersizes-guide';
import { type PageBox, type PrintOptions, resolvePrintBoxes, validatePrintOptions } from 'pdfnative';
import { get_custom_dimensions, get_service, type GetBindingTypesArgs, type GetCustomDimensionsArgs, type GetDimensionsArgs, type GetInkTypesArgs, type GetPaperTypesArgs, type GetSizesArgs, type ServicePublic } from 'printing-services';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POINTS_PER_UNIT = { pt: 1, in: 72, mm: 72 / 25.4, cm: 72 / 2.54 } satisfies Record<Required<FindOptions>['unit'], number>;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class Imposition extends Schema.Opaque<Imposition>()(Schema.Struct({ bleed: NonNegative, gutter: NonNegative, margin: NonNegative, rotate: Schema.Boolean })) {}

const Signature = Schema.Struct({ pageCount: Schema.Int.check(Schema.isGreaterThan(0)), pagesPerSignature: Schema.Int.check(Schema.isGreaterThanOrEqualTo(4), Schema.isMultipleOf(4)) });

class Paper extends Schema.Class<Paper, { readonly brand: unique symbol }>('Paper')({
    x0: Schema.Finite,
    y0: Schema.Finite,
    x1: Schema.Finite,
    y1: Schema.Finite,
}) {
    // --- [CONSTRUCTORS]

    static readonly NonNegative = NonNegative;
    static readonly Bounds = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]);

    static readonly fromBounds = ([x0, y0, x1, y1]: PageBox): Paper => Paper.make({ x0: Number.min(x0, x1), y0: Number.min(y0, y1), x1: Number.max(x0, x1), y1: Number.max(y0, y1) });

    static readonly fromSize = (width: number, height: number, unit: Required<FindOptions>['unit'] = 'pt'): Paper => Paper.fromBounds([0, 0, Paper.convert(width, unit, 'pt'), Paper.convert(height, unit, 'pt')]);

    static readonly convert = (value: number, from: Required<FindOptions>['unit'], to: Required<FindOptions>['unit']): number => (value * POINTS_PER_UNIT[from]) / POINTS_PER_UNIT[to];

    // --- [PRODUCTION]

    static readonly resolution = Schema.decodeResult(Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThanOrEqualTo(2400)));

    static readonly resolveBoxes = (print: PrintOptions, media: Paper, conformance?: boolean | string) =>
        Result.try({
            try: () => {
                validatePrintOptions(print, media.width, media.height, conformance);
                return resolvePrintBoxes(print, media.width, media.height);
            },
            catch: PdfError.of({ _tag: 'Engine', engine: 'pdfnative' }, 'Paper.resolveBoxes'),
        });

    static readonly fitOnSheet = (trim: Paper, sheet: Paper, options: Partial<Imposition> = {}) =>
        Schema.decodeResult(Imposition)({ bleed: 0, gutter: 0, margin: 0, rotate: true, ...options }).pipe(
            Result.flatMap(({ bleed, gutter, margin, rotate }) =>
                sheet.inset(margin).pipe(
                    Result.map((usable) => {
                        const layout = (width: number, height: number, rotated: boolean) => {
                            const columns = Math.floor((usable.width + gutter) / (width + 2 * bleed + gutter));
                            const rows = Math.floor((usable.height + gutter) / (height + 2 * bleed + gutter));
                            return { columns, rows, count: columns * rows, rotated, wasteRatio: 1 - (columns * rows * trim.area) / sheet.area };
                        };
                        return Array.max(
                            [layout(trim.width, trim.height, false), ...(rotate ? [layout(trim.height, trim.width, true)] : [])],
                            Order.mapInput(Order.Number, ({ count }) => count),
                        );
                    }),
                ),
            ),
        );

    static readonly signaturePlan = (pageCount: number, pagesPerSignature = 16) =>
        Schema.decodeResult(Signature)({ pageCount, pagesPerSignature }).pipe(
            Result.map((plan) => {
                const signatureCount = Math.ceil(plan.pageCount / plan.pagesPerSignature);
                return { ...plan, signatureCount, blankPages: signatureCount * plan.pagesPerSignature - plan.pageCount };
            }),
        );

    // --- [BOOKBINDING]

    static readonly serviceOptions = (service: Parameters<typeof get_service>[0], query: Omit<GetSizesArgs, 'numbers'> & GetBindingTypesArgs & GetPaperTypesArgs & GetInkTypesArgs = {}) => {
        const provider = get_service(service);
        return { provider, sizes: provider.get_sizes({ ...query, numbers: 'number' }), bindings: provider.get_binding_types(query), papers: provider.get_paper_types(query), inks: provider.get_ink_types(query), covers: provider.get_cover_types(query) };
    };

    static readonly bookCover = (request: ({ readonly _tag: 'Service'; readonly provider: ServicePublic } & Omit<GetDimensionsArgs, 'numbers'>) | ({ readonly _tag: 'Custom' } & Omit<GetCustomDimensionsArgs, 'numbers'>)) =>
        Result.try({
            try: () =>
                Match.valueTags(request, {
                    Service: (book) => book.provider.get_dimensions({ ...book, numbers: 'number' }),
                    Custom: (book) => get_custom_dimensions({ ...book, numbers: 'number' }),
                }),
            catch: PdfError.of({ _tag: 'Engine', engine: 'printing-services' }, 'Paper.bookCover'),
        });

    // --- [GEOMETRY]

    get width(): number {
        return this.x1 - this.x0;
    }

    get height(): number {
        return this.y1 - this.y0;
    }

    get area(): number {
        return this.width * this.height;
    }

    weight(gsm: number): number {
        return (Paper.convert(this.width, 'pt', 'mm') * Paper.convert(this.height, 'pt', 'mm') * gsm) / 1e6;
    }

    get orientation() {
        return ({ [-1]: 'portrait', 0: 'square', 1: 'landscape' } as const)[Order.Number(this.width, this.height)];
    }

    get bounds(): [number, number, number, number] {
        return [this.x0, this.y0, this.x1, this.y1];
    }

    contains(inner: Paper, tolerance = 0.01): boolean {
        return inner.x0 + tolerance >= this.x0 && inner.y0 + tolerance >= this.y0 && inner.x1 - tolerance <= this.x1 && inner.y1 - tolerance <= this.y1;
    }

    union(other: Paper): Paper {
        return Paper.fromBounds([Number.min(this.x0, other.x0), Number.min(this.y0, other.y0), Number.max(this.x1, other.x1), Number.max(this.y1, other.y1)]);
    }

    inset(amount: number) {
        return Schema.decodeResult(Schema.Finite.check(Schema.isLessThan(Number.min(this.width, this.height) / 2)))(amount).pipe(Result.map((value) => Paper.fromBounds([this.x0 + value, this.y0 + value, this.x1 - value, this.y1 - value])));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paper };
