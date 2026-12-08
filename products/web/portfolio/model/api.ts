import { Presigned } from '@rasm/object-storage/presigned';
import { CurrentUser } from '@rasm/web-hosting/auth/current-user';
import { Array, Option, Result, Schema, SchemaTransformation } from 'effect';
import { HttpApi, HttpApiClient, HttpApiEndpoint, HttpApiError, HttpApiGroup, HttpApiSchema } from 'effect/http-api';
import { Asset } from '#/model/asset';
import { PortfolioData, StoredPortfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

class Recovery extends Schema.Opaque<Recovery, { readonly brand: unique symbol }>()(Schema.Struct({ id: Asset.Id, name: Schema.NonEmptyString, status: Schema.Literals(['incomplete', 'cleanup', 'removing']) })) {}
const Revision = Schema.TemplateLiteralParser(['"', Schema.Natural, '"']).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.transform({ decode: ([, revision]) => revision, encode: (revision) => ['"', revision, '"'] as const })));
const draftEtag = { 'draft-etag': Revision.annotate({ description: 'Draft revision as a strong entity tag, sent in place of ETag because Cloudflare rewrites a strong ETag on a response it recompresses as weak, and If-Match compares strongly, so a weak tag never matches' }) };
const Upload = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String, width: Schema.optionalKey(Schema.Int) })) });
const Refusal = Schema.TaggedUnion({ Unknown: { key: Schema.String }, Size: { key: Schema.String }, Missing: { keys: Schema.NonEmptyArray(Schema.String) } });

// --- [ERRORS] --------------------------------------------------------------------------

class PreconditionFailed extends Schema.TaggedError<PreconditionFailed, { readonly brand: unique symbol }>()('PreconditionFailed', { revision: Schema.Natural }, { httpApiStatus: 412 }) {
    override get message() {
        return `Stored draft is at revision ${this.revision}`;
    }
}
class PlacementConflict extends Schema.TaggedError<PlacementConflict, { readonly brand: unique symbol }>()('PlacementConflict', { placements: Schema.NonEmptyArray(Schema.Struct({ path: Schema.Array(Schema.Union([Schema.String, Schema.Int])), assetId: Asset.Id })) }, { httpApiStatus: 409 }) {
    override get message() {
        return `Draft places unavailable files ${this.placements.map(({ assetId }) => assetId).join(', ')}`;
    }
}
class UploadRefused extends Schema.TaggedError<UploadRefused, { readonly brand: unique symbol }>()('UploadRefused', { reason: Refusal }, { httpApiStatus: 400 }) {
    override get message() {
        return Refusal.match(this.reason, {
            Unknown: ({ key }) => `Object ${key} belongs to no open upload`,
            Size: ({ key }) => `Object ${key} differs from its declared size or type`,
            Missing: ({ keys }) => `Objects ${keys.join(', ')} are not uploaded`,
        });
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const write = { headers: { 'if-match': Revision }, success: HttpApiSchema.WithHeaders(HttpApiSchema.NoContent, draftEtag), error: [PreconditionFailed, PlacementConflict] };
const contract = HttpApi.make('portfolio')
    .add(
        HttpApiGroup.make('documents')
            .add(
                HttpApiEndpoint.get('draft', '/draft', { success: HttpApiSchema.WithHeaders(PortfolioData, draftEtag) }),
                HttpApiEndpoint.put('save', '/draft', { payload: StoredPortfolio, ...write }),
                HttpApiEndpoint.put('publish', '/published', {
                    payload: StoredPortfolio.check(Schema.makeFilter(({ entries = [] }) => Array.filterMap(entries, ({ title }, index) => (title === undefined || title.trim() === '' ? Result.succeed({ path: ['entries', index, 'title'], issue: 'Title required to publish' }) : Result.failVoid)))),
                    ...write,
                }),
            )
            .middleware(CurrentUser.RequireAllowed),
        HttpApiGroup.make('assets')
            .add(
                HttpApiEndpoint.get('recovery', '/assets/recovery', { success: Schema.Array(Recovery) }),
                HttpApiEndpoint.post('discard', '/assets/:id/discard', { params: { id: Asset.Id }, error: [HttpApiError.NotFoundNoContent] }),
                HttpApiEndpoint.post('begin', '/assets', { payload: Asset.Stored, success: Upload, error: [HttpApiError.ConflictNoContent] }),
                HttpApiEndpoint.post('sign', '/assets/signatures', { payload: Presigned.UploadRequest, success: Presigned, error: [UploadRefused] }),
                HttpApiEndpoint.post('complete', '/assets/:id/uploads/:attempt', { params: { id: Asset.Id, attempt: Schema.String }, error: [UploadRefused, HttpApiError.ConflictNoContent] }),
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
    PlacementConflict,
    PreconditionFailed,
    Recovery,
    UploadRefused,
    locate: (asset: typeof Asset.Stored.Type): typeof Asset.Encoded =>
        Asset.Stored.match(asset, {
            image: ({ renditions, ...image }) => ({ ...image, href: href(image.id), ...(renditions !== undefined && { renditions: Array.map(renditions, (rendition) => ({ ...rendition, href: href(image.id, rendition.width) })) }) }),
            video: (video) => ({ ...video, href: href(video.id) }),
            pdf: (document) => ({ ...document, href: href(document.id) }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Api };
