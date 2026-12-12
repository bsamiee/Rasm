import { Array, ByteSize, Context, type Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const limit = ByteSize.fromInputUnsafe('100 MB');
const Id = Schema.String.check(Schema.isUUID()).pipe(Schema.brand('AssetId'));
const extent = Schema.Finite.check(Schema.isGreaterThan(0));
const dimensions = { width: extent, height: extent };
const page = { ...dimensions, label: Schema.optionalKey(Schema.String) };
class Sheet extends Schema.Opaque<Sheet>()(Schema.Struct({ ...page, number: Schema.Int.check(Schema.isGreaterThan(0)) })) {}
const file = { id: Id, name: Schema.NonEmptyString, size: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: ByteSize.toNumberUnsafe(limit) })) };
const located = { href: Schema.String };
const rendition = { width: Schema.Int.check(Schema.isGreaterThan(0)), size: file.size, mime: Schema.Literals(['image/jpeg', 'image/png']) };
const uniqueWidths = Schema.makeFilter((items: readonly { readonly width: number }[]) => new Set(items.map(({ width }) => width)).size === items.length, { expected: 'unique rendition widths' });
const image = { ...file, kind: Schema.tag('image'), mime: Schema.Literals(['image/jpeg', 'image/png', 'image/webp', 'image/avif']), ...dimensions };
const video = { ...file, kind: Schema.tag('video'), mime: Schema.Literals(['video/mp4', 'video/webm']), ...dimensions };
const pdf = { ...file, kind: Schema.tag('pdf'), mime: Schema.Literals(['application/pdf']), pages: Schema.NonEmptyArray(Schema.Struct(page)) };

class ImageAsset extends Schema.Class<ImageAsset, { readonly brand: unique symbol }>('ImageAsset')({ ...image, ...located, renditions: Schema.optionalKey(Schema.NonEmptyArray(Schema.Struct({ ...rendition, ...located })).check(uniqueWidths)) }) {}
class VideoAsset extends Schema.Class<VideoAsset, { readonly brand: unique symbol }>('VideoAsset')({ ...video, ...located }) {}
class PdfAsset extends Schema.Class<PdfAsset, { readonly brand: unique symbol }>('PdfAsset')({ ...pdf, ...located }) {
    get sheets() {
        return Array.map(this.pages, (sheet, index) => ({ ...sheet, number: index + 1 }));
    }
}
const kinds = Schema.Union([ImageAsset, VideoAsset, PdfAsset]).pipe(Schema.toTaggedUnion('kind'));

// --- [SERVICES] ------------------------------------------------------------------------

class Library extends Context.Service<Library, Record.ReadonlyRecord<typeof Id.Type, typeof kinds.Type>>()('@rasm/portfolio/model/asset/Library') {
    static readonly schema = Schema.Record(Id, kinds);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Asset = Object.assign(kinds, {
    Id,
    Library,
    Sheet,
    Stored: Schema.Union([Schema.Struct({ ...image, renditions: Schema.optionalKey(Schema.NonEmptyArray(Schema.Struct(rendition)).check(uniqueWidths)) }), Schema.Struct(video), Schema.Struct(pdf)]).pipe(Schema.toTaggedUnion('kind')),
    limit,
    json: Schema.fromJsonString(kinds),
    mediaTypes: kinds.members.flatMap((member) => member.fields.mime.literals),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Asset, type ImageAsset, type PdfAsset, type VideoAsset };
