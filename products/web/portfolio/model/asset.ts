import { Array, ByteSize, Context, type Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const limit = ByteSize.fromInputUnsafe('100 MB');
const Id = Schema.String.check(Schema.isUUID()).pipe(Schema.brand('AssetId'));
const extent = Schema.Finite.check(Schema.isGreaterThan(0));
const dimensions = { width: extent, height: extent };
const page = { ...dimensions, label: Schema.optionalKey(Schema.String) };
class Sheet extends Schema.Opaque<Sheet>()(Schema.Struct({ ...page, number: Schema.Int.check(Schema.isGreaterThan(0)) })) {}
const file = { id: Id, name: Schema.NonEmptyString, size: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: ByteSize.toNumberUnsafe(limit) })) };
class ImageAsset extends Schema.Class<ImageAsset, { readonly brand: unique symbol }>('ImageAsset')({
    ...file,
    kind: Schema.tag('image'),
    mime: Schema.Literals(['image/jpeg', 'image/png', 'image/webp', 'image/avif']),
    ...dimensions,
    renditions: Schema.optionalKey(
        Schema.NonEmptyArray(Schema.Struct({ width: Schema.Int.check(Schema.isGreaterThan(0)), size: file.size, mime: Schema.Literals(['image/jpeg', 'image/png']) })).check(Schema.makeFilter((items) => new Set(items.map(({ width }) => width)).size === items.length, { expected: 'unique rendition widths' })),
    ),
}) {}
class VideoAsset extends Schema.Class<VideoAsset, { readonly brand: unique symbol }>('VideoAsset')({ ...file, kind: Schema.tag('video'), mime: Schema.Literals(['video/mp4', 'video/webm']), ...dimensions }) {}
class PdfAsset extends Schema.Class<PdfAsset, { readonly brand: unique symbol }>('PdfAsset')({ ...file, kind: Schema.tag('pdf'), mime: Schema.Literals(['application/pdf']), pages: Schema.NonEmptyArray(Schema.Struct(page)) }) {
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

const Asset = Object.assign(kinds, { Id, Library, Sheet, limit, json: Schema.fromJsonString(kinds), mediaTypes: kinds.members.flatMap((member) => member.fields.mime.literals) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Asset };
