import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Match, Option, Result, Schema, Struct } from 'effect';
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
            try: () =>
                Match.valueTags(book, {
                    Service: ({ service, ...rest }) => {
                        const provider = get_service(service);
                        return { offered: isOffered(provider, rest), cover: provider.get_dimensions({ ...rest, numbers: 'number' }) };
                    },
                    Custom: (rest) => ({ offered: true, cover: get_custom_dimensions({ ...rest, numbers: 'number' }) }),
                }),
            catch: PdfError.from({ _tag: 'Invalid' }, 'book cover'),
        }).pipe(
            Result.filterOrFail(
                ({ offered }) => offered,
                () => PdfError.of({ _tag: 'Invalid' }, 'binding, paper and ink of the book'),
            ),
            Result.map(({ cover: { unit, ...cover } }) => {
                const points = (value: number) => Length.of(value, unit === 'inch' ? 'in' : 'mm').to('pt');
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

const isOffered = (provider: ServicePublic, book: Omit<GetDimensionsArgs, 'numbers'>): boolean =>
    [
        { choice: book.binding_type, offered: provider.get_binding_types({ ...Struct.pick(book, ['pages', 'paper_type', 'ink_type']), ...(typeof book.size === 'string' && { size: book.size }) }) },
        { choice: book.paper_type, offered: provider.get_paper_types(Struct.pick(book, ['binding_type', 'ink_type'])) },
        { choice: book.ink_type, offered: provider.get_ink_types(Struct.pick(book, ['binding_type', 'paper_type'])) },
    ].every(({ choice, offered }) => choice === undefined || offered.some(({ id }) => id === choice));

// --- [EXPORTS] -------------------------------------------------------------------------

export { BookCover };
