import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Match, Option, Result, Schema } from 'effect';
import { get_custom_dimensions, get_service, type GetBindingTypesArgs, type GetCustomDimensionsArgs, type GetDimensionsArgs, type GetInkTypesArgs, type GetPaperTypesArgs, type GetSizesArgs, type Region, type ServicePublic } from 'printing-services';
import { PdfError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Service = Parameters<typeof get_service>[0];

class BookCover extends Schema.Class<BookCover, { readonly brand: unique symbol }>('BookCover')({
    media: Box.Size,
    trim: Box,
    bleed: Box.Extent,
    margin: Box.Extent,
    back: Box,
    front: Box,
    spine: Schema.Option(Box),
    barcode: Box,
    spineText: Schema.Boolean,
    interior: Schema.Struct({ trim: Box.Size, bleed: Box.Extent, gutter: Box.Extent, blankPages: Schema.Natural }),
}) {
    static readonly of = (book: ({ readonly _tag: 'Service'; readonly service: Service } & Omit<GetDimensionsArgs, 'numbers'>) | ({ readonly _tag: 'Custom' } & Omit<GetCustomDimensionsArgs, 'numbers'>)): Result.Result<BookCover, PdfError> =>
        Result.try({
            try: () => Match.valueTags(book, { Service: ({ service, ...rest }) => ({ offered: isOffered(get_service(service), rest), cover: get_service(service).get_dimensions({ ...rest, numbers: 'number' }) }), Custom: (rest) => ({ offered: true, cover: get_custom_dimensions({ ...rest, numbers: 'number' }) }) }),
            catch: PdfError.from({ _tag: 'Invalid' }, 'book cover'),
        }).pipe(
            Result.filterOrFail(
                ({ offered }) => offered,
                () => PdfError.of({ _tag: 'Invalid' }, 'binding, paper and ink of the book'),
            ),
            Result.map(({ cover: { unit, ...cover } }) => {
                const points = (value: number) => Length.to({ _tag: 'Absolute', value, unit: unit === 'inch' ? 'in' : 'mm' }, 'pt');
                const region = ({ x, y, w, h }: Region<number>) => Box.make({ x: points(x), y: points(y), width: points(w), height: points(h) });
                return BookCover.make({
                    media: { width: points(cover.cover_total_width), height: points(cover.cover_total_height) },
                    trim: Box.make({ x: points(cover.cover_bleed), y: points(cover.cover_bleed), width: points(cover.cover_trim_width), height: points(cover.cover_trim_height) }),
                    bleed: points(cover.cover_bleed),
                    margin: points(cover.cover_margin),
                    back: region(cover.cover_region_back),
                    front: region(cover.cover_region_front),
                    spine: cover.cover_has_spine ? Option.some(region(cover.cover_region_spine)) : Option.none(),
                    barcode: region(cover.cover_region_barcode),
                    spineText: cover.cover_has_spine_text,
                    interior: { trim: { width: points(cover.interior_trim_width), height: points(cover.interior_trim_height) }, bleed: points(cover.interior_bleed), gutter: points(cover.interior_gutter), blankPages: cover.interior_blank_pages },
                });
            }),
        );

    static readonly choices = (service: Service, query: Omit<GetSizesArgs, 'numbers'> & GetBindingTypesArgs & GetPaperTypesArgs & GetInkTypesArgs = {}) => {
        const provider = get_service(service);
        return { sizes: provider.get_sizes({ ...query, numbers: 'number' }), bindings: provider.get_binding_types(query), papers: provider.get_paper_types(query), inks: provider.get_ink_types(query), covers: provider.get_cover_types(query) };
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOffered = (provider: ServicePublic, { binding_type, pages, paper_type, ink_type, size }: Omit<GetDimensionsArgs, 'numbers'>): boolean => {
    const paper = paper_type === undefined ? {} : { paper_type };
    const ink = ink_type === undefined ? {} : { ink_type };
    return [
        { chosen: binding_type, offered: provider.get_binding_types({ pages, ...paper, ...ink, ...(typeof size === 'string' && { size }) }) },
        { chosen: paper_type, offered: provider.get_paper_types({ binding_type, ...ink }) },
        { chosen: ink_type, offered: provider.get_ink_types({ binding_type, ...paper }) },
    ].every(({ chosen, offered }) => chosen === undefined || offered.some(({ id }) => id === chosen));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BookCover };
