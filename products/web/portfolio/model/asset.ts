import { MediaAsset } from '@rasm/web-media/asset';
import { Array, ByteSize, Context, type Record, Schema, Struct } from 'effect';
import { Labels } from '#/model/labels';

// --- [VALUES] --------------------------------------------------------------------------

const path = '/api/assets';
const maxSize = ByteSize.megabytes(100);

// --- [TYPES] ---------------------------------------------------------------------------

const Id = Schema.String.check(Schema.isUUID()).pipe(Schema.brand('AssetId'));
const positive = Schema.Int.check(Schema.isGreaterThan(0));
const extent = Schema.Finite.check(Schema.isGreaterThan(0));
const dimensions = { width: extent, height: extent };
const file = { id: Id, name: Schema.NonEmptyString, size: Schema.ByteSizeFromNumber.check(Schema.makeIsBetween({ order: ByteSize.Order })({ minimum: ByteSize.bytes(1), maximum: maxSize })) };
const Rendition = Schema.Struct({ width: positive, size: file.size, mime: Schema.Literals(['image/jpeg', 'image/png']) });
const renditions = Rendition.pipe(Schema.NonEmptyArray, Schema.check(Schema.makeFilter((items) => new Set(items.map(({ width }) => width)).size === items.length, { expected: 'unique rendition widths' })), Schema.optionalKey);
const page = { ...dimensions, label: Schema.optionalKey(Schema.String), renditions };
const Sheet = Schema.Struct({ ...page, number: positive });
const StoredObject = Schema.Struct({ key: Schema.String, sheet: Schema.optionalKey(positive), width: Schema.optionalKey(positive), uploadId: Schema.optionalKey(Schema.String) });
const ConvertedType = Schema.Literals(['video/quicktime']);

const kinds = Schema.Union([
    Schema.Struct({ ...file, kind: Schema.tag('image'), mime: Schema.Literals(['image/jpeg', 'image/png', 'image/webp', 'image/avif']), ...dimensions, ...Struct.pick(MediaAsset.cases.image.fields, ['dynamicRange', 'placeholder']), renditions }),
    Schema.Struct({ ...file, kind: Schema.tag('video'), mime: Schema.Literals(['video/mp4', 'video/webm']), ...dimensions, ...Struct.pick(MediaAsset.cases.video.fields, ['placeholder']) }),
    Schema.Struct({ ...file, kind: Schema.tag('pdf'), mime: Schema.Literals(['application/pdf']), pages: Schema.NonEmptyArray(Schema.Struct(page)) }),
]).pipe(Schema.toTaggedUnion('kind'));

class Library extends Context.Service<Library, Record.ReadonlyRecord<typeof Id.Type, typeof kinds.Type>>()('@rasm/portfolio/model/asset/Library') {
    static readonly schema = Schema.Record(Id, kinds);
}

const Asset = Object.assign(kinds, {
    ConvertedType,
    Id,
    Library,
    Sheet,
    StoredObject,
    href: ({ id }: Pick<typeof kinds.Type, 'id'>, width?: number, sheet?: number) => [[path, id, ...Array.fromNullishOr(width)].join('/'), ...Array.fromNullishOr(sheet).map((number) => `sheet=${number}`)].join('?'),
    maxSize,
    acceptedTypes: [...kinds.members.flatMap((member) => member.fields.mime.literals), ...ConvertedType.literals],
    path,
    sheetLabel: ({ number, label }: Pick<typeof Sheet.Type, 'number' | 'label'>, { pages }: Pick<typeof kinds.cases.pdf.Type, 'pages'>) => Labels.joinDetails([`Sheet ${number} of ${pages.length}`, label]),
    sheets: ({ pages }: typeof kinds.cases.pdf.Type) => Array.map(pages, (sheet, index) => ({ ...sheet, number: index + 1 })),
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Asset };
