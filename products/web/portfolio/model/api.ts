import { PresignedUrl } from '@rasm/object-storage/presigned-url';
import { RequireAllowed } from '@rasm/web-hosting/auth/require-allowed';
import { Schema, SchemaTransformation, String } from 'effect';
import { HttpApi, HttpApiEndpoint, HttpApiError, HttpApiGroup, HttpApiSchema } from 'effect/http-api';
import { Asset } from '#/model/asset';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const IncompleteUpload = Schema.Struct({ id: Asset.Id, name: Schema.NonEmptyString, status: Schema.Literals(['incomplete', 'leftover', 'removing']) });
const Revision = Schema.TemplateLiteralParser(['"', Schema.Natural, '"']).pipe(Schema.decodeTo(Schema.Natural, SchemaTransformation.transform({ decode: ([, revision]) => revision, encode: (revision) => ['"', revision, '"'] as const })));
const draftEtag = { 'draft-etag': Revision };
const Attempt = Schema.Struct({ attempt: Schema.String, objects: Schema.Array(Schema.Struct({ key: Schema.String, width: Schema.optionalKey(Schema.Int), uploadId: Schema.optionalKey(Schema.String) })) });

const Refusal = Schema.TaggedUnion({
    PreconditionFailed: { revision: Schema.Natural },
    PlacementConflict: { placements: Schema.NonEmptyArray(Schema.Struct({ path: Schema.Array(Schema.Union([Schema.String, Schema.Int])), assetId: Asset.Id })) },
    UploadRefused: { reason: Schema.Literals(['Unknown', 'Missing', 'Mismatch']), keys: Schema.NonEmptyArray(Schema.String) },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const write = { headers: { 'if-match': Revision }, success: HttpApiSchema.WithHeaders(HttpApiSchema.NoContent, draftEtag), error: [Refusal.cases.PreconditionFailed.pipe(HttpApiSchema.status('PreconditionFailed')), Refusal.cases.PlacementConflict.pipe(HttpApiSchema.status('Conflict'))] };
const refused = Refusal.cases.UploadRefused.pipe(HttpApiSchema.status('BadRequest'));
const asset = { id: Asset.Id };
const upload = { ...asset, attempt: Schema.String };
const Api = Object.assign(
    HttpApi.make('portfolio').add(
        HttpApiGroup.make('documents')
            .add(
                HttpApiEndpoint.get('draft', '/draft', { success: HttpApiSchema.WithHeaders(Portfolio.Document, draftEtag) }),
                HttpApiEndpoint.put('save', '/draft', { payload: Portfolio.Stored, ...write }),
                HttpApiEndpoint.put('publish', '/published', { payload: Portfolio.Stored.check(Schema.makeFilter(({ entries = [] }) => entries.flatMap(({ title = '' }, index) => (String.hasNonWhitespace(title) ? [] : [{ path: ['entries', index, 'title'], issue: 'Title required to publish' }])))), ...write }),
            )
            .prefix('/api')
            .middleware(RequireAllowed),
        HttpApiGroup.make('assets')
            .add(
                HttpApiEndpoint.get('incomplete', '/recovery', { success: Schema.Array(IncompleteUpload) }),
                HttpApiEndpoint.post('begin', '/', { payload: Schema.revealCodec(Asset), success: Attempt, error: [HttpApiError.ConflictNoContent] }),
                HttpApiEndpoint.post('sign', '/:id/uploads/:attempt/signatures', { params: upload, payload: PresignedUrl.Upload, success: PresignedUrl, error: [refused] }),
                HttpApiEndpoint.post('complete', '/:id/uploads/:attempt', { params: upload, error: [refused, HttpApiError.ConflictNoContent] }),
                HttpApiEndpoint.post('discard', '/:id/discard', { params: asset, error: [HttpApiError.NotFoundNoContent] }),
                HttpApiEndpoint.delete('delete', '/:id', { params: asset, error: [HttpApiError.NotFoundNoContent, HttpApiError.ConflictNoContent] }),
            )
            .middleware(RequireAllowed)
            .add(HttpApiEndpoint.get('read', '/:id/:width?', { params: { ...asset, width: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt())) }, error: [HttpApiError.NotFoundNoContent, HttpApiError.ServiceUnavailableNoContent] }))
            .prefix(Asset.path),
    ),
    { IncompleteUpload, Refusal },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Api };
