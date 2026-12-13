import { Array, Effect, Match, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation } from 'effect';
import { Asset, type ImageAsset, type PdfAsset, type VideoAsset } from '#/model/asset';
import { Prose } from '#/model/prose';

// --- [CONSTANTS] -----------------------------------------------------------------------

const focus = { minimum: 0, maximum: 100 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const reference = <K extends (typeof Asset.Type)['kind']>(kind: K) =>
    Asset.Id.pipe(
        Schema.decodeTo(Schema.toType(Asset.cases[kind]), {
            decode: SchemaGetter.transformEffect((assetId, options) =>
                Asset.Library.pipe(
                    Effect.flatMap((assets) => Effect.fromOption(Record.get(assets, assetId), () => new SchemaIssue.InvalidValue({ message: `File ${assetId} missing from library` }, assetId, options))),
                    Effect.filterOrFail(Asset.isAnyOf([kind]), (other) => new SchemaIssue.InvalidValue({ message: `${other.name} is ${other.kind}, placement needs ${kind}` }, assetId, options)),
                ),
            ),
            encode: SchemaGetter.transform(({ id }) => id),
        }),
    );
const text = { caption: Prose, alt: Prose, description: Prose };
const encodeAssetId = Schema.encodeKeys({ asset: 'assetId' });
const placed = <K extends (typeof Asset.Type)['kind'], F extends Schema.Struct.Fields>(kind: K, fields: F) => Schema.Struct({ ...text, kind: Schema.Literal(kind), asset: reference(kind), ...fields }).pipe(encodeAssetId);
const percentage = Schema.Finite.check(Schema.isBetween(focus));
const placements = Schema.Union([
    placed('image', { role: Schema.Literal('drawing') }),
    placed('image', { role: Schema.Literal('photograph'), framing: Schema.Union([Schema.Struct({ mode: Schema.Literal('contain') }), Schema.Struct({ mode: Schema.Literal('cover'), x: percentage, y: percentage })]) }),
    placed('pdf', { page: Asset.Sheet.fields.number }).pipe(
        Schema.decodeTo(Schema.Struct({ ...text, kind: Schema.Literal('pdf'), asset: Schema.toType(Asset.cases.pdf), page: Asset.Sheet }), {
            decode: SchemaGetter.transformEffect((placement, options) =>
                Array.get(placement.asset.sheets, placement.page - 1).pipe(
                    Effect.fromOption(() => new SchemaIssue.InvalidValue({ message: `${placement.asset.name} sheet ${placement.page} is outside 1–${placement.asset.pages.length}` }, placement, options)),
                    Effect.map((page) => ({ ...placement, page })),
                ),
            ),
            encode: SchemaGetter.transform((placement) => ({ ...placement, page: placement.page.number })),
        }),
    ),
    placed('video', {
        poster: Schema.optionalKey(Schema.Struct({ assetId: reference('image') }).pipe(Schema.decodeTo(Schema.toType(Asset.cases.image), SchemaTransformation.transform({ decode: ({ assetId }) => assetId, encode: (assetId) => ({ assetId }) })))),
    }),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const dimensions = Match.type<typeof placements.Type>().pipe(
    Match.when({ kind: 'image', role: 'photograph', framing: { mode: 'cover' } }, () => ({ width: 4, height: 3 })),
    Match.when({ kind: 'pdf' }, ({ page }) => page),
    Match.orElse(({ asset }) => asset),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Placement: Schema.Codec<typeof placements.Type, typeof placements.Encoded, typeof placements.DecodingServices> & {
    readonly focus: typeof focus;
    readonly fromAsset: (asset: (typeof placements.Type)['asset']) => Array.NonEmptyReadonlyArray<typeof placements.Type>;
    readonly ratio: (placement: typeof placements.Type) => number;
} = Object.assign(placements, {
    focus,
    fromAsset: (asset: (typeof placements.Type)['asset']): Array.NonEmptyReadonlyArray<typeof placements.Type> =>
        Asset.match(asset, {
            pdf: (document: PdfAsset) => Array.map(document.sheets, (page) => ({ kind: 'pdf', asset: document, page }) as const),
            video: (video: VideoAsset) => [{ kind: 'video', asset: video }] as const,
            image: (image: ImageAsset) => [{ kind: 'image', asset: image, role: 'drawing' }] as const,
        }),
    ratio: (placement: typeof placements.Type) => {
        const { width, height } = dimensions(placement);
        return width / height;
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placement };
