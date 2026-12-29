import { Array, Effect, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { optionalText } from '#/model/optional-text';

// --- [VALUES] --------------------------------------------------------------------------

const focalPointRange = { minimum: 0, maximum: 100 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const reference = <K extends (typeof Asset.Type)['kind']>(kind: K) =>
    Asset.Id.pipe(
        Schema.decodeTo(Schema.toType(Asset.cases[kind]), {
            decode: SchemaGetter.transformEffect((assetId, options) =>
                Asset.Library.pipe(
                    Effect.flatMap((assets) => Effect.fromOption(Record.get(assets, assetId), () => new SchemaIssue.InvalidValue({ message: `File ${assetId} missing from library` }, assetId, options))),
                    Effect.filterOrFail(Asset.isAnyOf([kind]), (asset) => new SchemaIssue.InvalidValue({ message: `${asset.name} is ${asset.kind}, placement needs ${kind}` }, assetId, options)),
                ),
            ),
            encode: SchemaGetter.transform(({ id }) => id),
        }),
    );
const text = Struct.Record(['caption', 'alt', 'description'], optionalText());
const placementSchema = <K extends (typeof Asset.Type)['kind'], F extends Schema.Struct.Fields>(kind: K, fields: F) => Schema.Struct({ ...text, kind: Schema.Literal(kind), asset: reference(kind), ...fields }).pipe(Schema.encodeKeys({ asset: 'assetId' }));
const percentage = Schema.Finite.check(Schema.isBetween(focalPointRange));
const placements = Schema.revealCodec(
    Schema.Union([
        placementSchema('image', { role: Schema.Literal('drawing') }),
        placementSchema('image', { role: Schema.Literal('photograph'), framing: Schema.Union([Schema.Struct({ mode: Schema.Literal('contain') }), Schema.Struct({ mode: Schema.Literal('cover'), x: percentage, y: percentage })]) }),
        placementSchema('pdf', { page: Asset.Sheet.fields.number }).pipe(
            Schema.decodeTo(Schema.Struct({ ...text, kind: Schema.Literal('pdf'), asset: Schema.toType(Asset.cases.pdf), page: Schema.toType(Asset.Sheet) }), {
                decode: SchemaGetter.transformEffect((placement, options) =>
                    Array.get(placement.asset.pages, placement.page - 1).pipe(
                        Effect.fromOption(() => new SchemaIssue.InvalidValue({ message: `${placement.asset.name} sheet ${placement.page} is outside 1–${placement.asset.pages.length}` }, placement, options)),
                        Effect.map((page) => ({ ...placement, page: { ...page, number: placement.page } })),
                    ),
                ),
                encode: SchemaGetter.transform((placement) => ({ ...placement, page: placement.page.number })),
            }),
        ),
        placementSchema('video', { poster: Schema.optionalKey(Schema.Struct({ assetId: reference('image') }).pipe(Schema.decodeTo(Schema.toType(Asset.cases.image), SchemaTransformation.transform({ decode: ({ assetId }) => assetId, encode: (assetId) => ({ assetId }) })))) }),
    ]),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const crop = (placement: typeof placements.Type) => (placement.kind === 'image' && placement.role === 'photograph' && placement.framing.mode === 'cover' ? placement.framing : undefined);
const title = (placement: typeof placements.Type) => Labels.joinDetails([placement.caption ?? placement.asset.name, placement.kind === 'pdf' ? Asset.sheetLabel(placement.page, placement.asset) : undefined]);

const Placement = Object.assign(placements, {
    crop,
    describe: (placement: typeof placements.Type) => placement.alt ?? title(placement),
    descriptionLabel: ({ kind }: typeof placements.Type) => (kind === 'video' ? 'Description or transcript' : 'Detailed description'),
    focalPointRange,
    fromAsset: (file: typeof Asset.Type) =>
        Asset.match(file, {
            image: (asset): Array.NonEmptyReadonlyArray<typeof placements.Type> => [{ kind: 'image', asset, role: 'drawing' }],
            video: (asset): Array.NonEmptyReadonlyArray<typeof placements.Type> => [{ kind: 'video', asset }],
            pdf: (asset): Array.NonEmptyReadonlyArray<typeof placements.Type> => Array.map(Asset.sheets(asset), (page) => ({ kind: 'pdf', asset, page })),
        }),
    aspectRatio: (placement: typeof placements.Type) => {
        const { width, height } = placement.kind === 'pdf' ? placement.page : placement.asset;
        return crop(placement) === undefined ? width / height : 4 / 3;
    },
    title,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placement };
