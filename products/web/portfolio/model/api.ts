import { Presigned } from '@rasm/object-storage/presigned';
import { CurrentUser } from '@rasm/web-hosting/auth/current-user';
import { Array, ErrorReporter, Option, Result, Schema, SchemaTransformation } from 'effect';
import { HttpApi, HttpApiClient, HttpApiEndpoint, HttpApiError, HttpApiGroup, HttpApiSchema } from 'effect/http-api';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

class Recovery extends Schema.Opaque<Recovery>()(Schema.Struct({ id: Asset.Id, name: Schema.NonEmptyString, status: Schema.Literals(['incomplete', 'cleanup', 'removing']) })) {}
const Revision = Schema.TemplateLiteralParser(['"', Schema.Natural, '"']).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.transform({ decode: ([, revision]) => revision, encode: (revision) => ['"', revision, '"'] as const })));
const draftEtag = { 'draft-etag': Revision };
const Upload = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String, width: Schema.optionalKey(Schema.Int) })) });
const Refusal = Schema.TaggedUnion({ Unknown: { key: Schema.String }, Size: { key: Schema.String }, Missing: { keys: Schema.NonEmptyArray(Schema.String) } });

// --- [ERRORS] --------------------------------------------------------------------------

class PreconditionFailedError extends Schema.TaggedError<PreconditionFailedError, { readonly brand: unique symbol }>()('PreconditionFailedError', { revision: Schema.Natural, message: Schema.String }, { httpApiStatus: 412 }) {
    static readonly of = (revision: number) => PreconditionFailedError.make({ revision, message: `Stored draft is at revision ${revision}` });

    override get [ErrorReporter.ignore]() {
        return true;
    }
}
class PlacementConflictError extends Schema.TaggedError<PlacementConflictError, { readonly brand: unique symbol }>()(
    'PlacementConflictError',
    { placements: Schema.NonEmptyArray(Schema.Struct({ path: Schema.Array(Schema.Union([Schema.String, Schema.Int])), assetId: Asset.Id })), message: Schema.String },
    { httpApiStatus: 409 },
) {
    static readonly of = (placements: PlacementConflictError['placements']) => PlacementConflictError.make({ placements, message: `Draft places unavailable files ${placements.map(({ assetId }) => assetId).join(', ')}` });

    override get [ErrorReporter.ignore]() {
        return true;
    }
}
class UploadRefusedError extends Schema.TaggedError<UploadRefusedError, { readonly brand: unique symbol }>()('UploadRefusedError', { reason: Refusal, message: Schema.String }, { httpApiStatus: 400 }) {
    static readonly of = (reason: UploadRefusedError['reason']) =>
        UploadRefusedError.make({
            reason,
            message: Refusal.match(reason, {
                Unknown: ({ key }) => `Object ${key} belongs to no open upload`,
                Size: ({ key }) => `Object ${key} differs from its declared size or type`,
                Missing: ({ keys }) => `Objects ${keys.join(', ')} are not uploaded`,
            }),
        });

    override get [ErrorReporter.ignore]() {
        return true;
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const write = { headers: { 'if-match': Revision }, success: HttpApiSchema.WithHeaders(HttpApiSchema.NoContent, draftEtag), error: [PreconditionFailedError, PlacementConflictError] };
const contract = HttpApi.make('portfolio')
    .add(
        HttpApiGroup.make('documents')
            .add(
                HttpApiEndpoint.get('draft', '/draft', { success: HttpApiSchema.WithHeaders(Portfolio.Data, draftEtag) }),
                HttpApiEndpoint.put('save', '/draft', { payload: Portfolio.Stored, ...write }),
                HttpApiEndpoint.put('publish', '/published', {
                    payload: Portfolio.Stored.check(Schema.makeFilter(({ entries = [] }) => Array.filterMap(entries, ({ title }, index) => (title === undefined || title.trim() === '' ? Result.succeed({ path: ['entries', index, 'title'], issue: 'Title required to publish' }) : Result.failVoid)))),
                    ...write,
                }),
            )
            .middleware(CurrentUser.RequireAllowed),
        HttpApiGroup.make('assets')
            .add(
                HttpApiEndpoint.get('recovery', '/assets/recovery', { success: Schema.Array(Recovery) }),
                HttpApiEndpoint.post('discard', '/assets/:id/discard', { params: { id: Asset.Id }, error: [HttpApiError.NotFoundNoContent] }),
                HttpApiEndpoint.post('begin', '/assets', { payload: Asset.Stored, success: Upload, error: [HttpApiError.ConflictNoContent] }),
                HttpApiEndpoint.post('sign', '/assets/signatures', { payload: Presigned.UploadRequest, success: Presigned, error: [UploadRefusedError] }),
                HttpApiEndpoint.post('complete', '/assets/:id/uploads/:attempt', { params: { id: Asset.Id, attempt: Schema.String }, error: [UploadRefusedError, HttpApiError.ConflictNoContent] }),
                HttpApiEndpoint.delete('delete', '/assets/:id', { params: { id: Asset.Id }, error: [HttpApiError.ConflictNoContent] }),
            )
            .middleware(CurrentUser.RequireAllowed)
            .add(
                HttpApiEndpoint.get('read', '/assets/:id/:width?', {
                    params: { id: Asset.Id, width: Schema.OptionFromOptionalKey(Schema.FiniteFromString.check(Schema.isInt())) },
                    error: [HttpApiError.NotFoundNoContent, HttpApiError.ServiceUnavailableNoContent],
                }),
            ),
    )
    .prefix('/api');
const urls = HttpApiClient.urlBuilder(contract);
const href = (id: typeof Asset.Id.Type, width?: number) => urls.assets.read({ params: { id, width: Option.fromUndefinedOr(width) } });
const Api = Object.assign(contract, {
    PlacementConflictError,
    PreconditionFailedError,
    Recovery,
    UploadRefusedError,
    locate: (asset: typeof Asset.Stored.Type): typeof Asset.Encoded =>
        Asset.Stored.match(asset, {
            image: ({ renditions, ...image }) => ({ ...image, href: href(image.id), ...(renditions !== undefined && { renditions: Array.map(renditions, (rendition) => ({ ...rendition, href: href(image.id, rendition.width) })) }) }),
            video: (video) => ({ ...video, href: href(video.id) }),
            pdf: (document) => ({ ...document, href: href(document.id) }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Api, type PlacementConflictError, type PreconditionFailedError, type UploadRefusedError };
