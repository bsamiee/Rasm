import { Array, Effect, Match, Optic, Option, Schema, SchemaIssue, String, Struct } from 'effect';
import { FetchHttpClient, type HttpClientError } from 'effect/http';
import { type HttpApi, HttpApiClient, type HttpApiEndpoint, type HttpApiGroup } from 'effect/http-api';
import { Command, UiSchema } from 'effect/ui';
import { Api, type PlacementConflictError, type PreconditionFailedError, type UploadRefusedError } from '#/model/api';
import { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

const RequestError = Schema.TaggedUnion({
    SchemaError: { issue: Schema.declare(SchemaIssue.isIssue, { expected: 'SchemaIssue' }) },
    PlacementConflictError: { placements: Schema.Array(Api.PlacementConflictError.fields.placements.value) },
    PreconditionFailedError: { revision: Api.PreconditionFailedError.fields.revision },
    UploadRefusedError: { message: Schema.String },
    Unauthorized: {},
    Forbidden: {},
    NotFound: {},
    Conflict: {},
    ServiceUnavailable: {},
    HttpClientError: {},
});

const Remote = <F extends Schema.Struct.Fields>(loaded: F) => UiSchema.TaggedEnum({ Loading: {}, Loaded: loaded, Failed: { error: RequestError } });

const UploadDestination = Schema.TaggedUnion({
    Library: {},
    Hero: {},
    Entry: { id: Portfolio.Entry.fields.id },
});

const PickedFile = Schema.declare((input): input is File => input instanceof File);

const UploadStatus = Schema.TaggedUnion({
    Queued: {},
    Reading: {},
    Uploading: { asset: Asset.Id, uploaded: Schema.ByteSize, total: Schema.ByteSize },
    Saving: { asset: Asset.Id },
    Done: { asset: Asset.Id, compositions: Schema.Array(Portfolio.Composition.fields.id) },
    Failed: { message: Schema.String, asset: Schema.NullOr(Asset.Id) },
});

class UploadItem extends Schema.Opaque<UploadItem>()(Schema.Struct({ id: Schema.String, file: PickedFile, destination: UploadDestination, status: UploadStatus })) {}

const portfolioCodec: Schema.Codec<Portfolio> = Schema.toType(Portfolio);
const assetsCodec: Schema.Codec<typeof Asset.Library.schema.Type> = Schema.toType(Asset.Library.schema);

class Draft extends Schema.Opaque<Draft>()(
    Schema.Struct({
        portfolio: portfolioCodec,
        saved: portfolioCodec,
        assets: assetsCodec,
        revision: Schema.Natural,
    }),
) {}

const DraftLoad = Remote({ draft: Draft });

const RecoveryLoad = Remote({ uploads: Schema.Array(Api.Recovery) });

const SaveDraftOutcome = UiSchema.TaggedEnum({
    Saved: { portfolio: portfolioCodec, assets: assetsCodec, revision: Schema.Natural, publish: Schema.Boolean },
    Failed: { error: RequestError, portfolio: portfolioCodec },
});

const DeleteAssetOutcome = Schema.TaggedUnion({
    Deleted: { id: Asset.Id },
    Failed: { error: RequestError },
});

const DiscardUploadOutcome = Schema.TaggedUnion({
    Discarded: { upload: Api.Recovery },
    Failed: { upload: Api.Recovery, error: RequestError },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = HttpApiClient.make(Api);

const toRequestError = Match.type<(typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError>().pipe(
    Match.tag('SchemaError', ({ issue }) => RequestError.cases.SchemaError.make({ issue })),
    Match.tag('PlacementConflictError', ({ placements }: PlacementConflictError) => RequestError.cases.PlacementConflictError.make({ placements })),
    Match.tag('PreconditionFailedError', ({ revision }: PreconditionFailedError) => RequestError.cases.PreconditionFailedError.make({ revision })),
    Match.tag('UploadRefusedError', ({ message }: UploadRefusedError) => RequestError.cases.UploadRefusedError.make({ message })),
    Match.orElse(({ _tag }) => ({ _tag })),
);

const request = <A, B>(run: (api: Effect.Success<typeof client>) => Effect.Effect<A, (typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError>, failed: (error: typeof RequestError.Type) => B) =>
    client.pipe(
        Effect.flatMap(run),
        Effect.catch((error) => Effect.succeed(failed(toRequestError(error)))),
        Effect.provide(FetchHttpClient.layer),
    );

const updatePortfolio =
    (update: (portfolio: Portfolio) => Portfolio) =>
    (draft: Draft): Draft => ({ ...draft, portfolio: update(draft.portfolio) });

const isPendingUpload = ({ status }: UploadItem): boolean => !UploadStatus.guards.Done(status);

const encodePortfolio = Schema.encodeEffect(Portfolio);

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorState = {
    Tab: Schema.Literals(['entries', 'files', 'profile']),
    EntryField: Schema.Literals(['title', 'year', 'location', 'description', 'role', 'credits']),
    ProfileField: Schema.Literals(['name', 'introduction', 'email']),
    Workspace: Schema.TaggedUnion({
        Entries: { last: Schema.NullOr(Portfolio.Entry.fields.id) },
        Entry: { entry: Portfolio.Entry.fields.id, composition: Schema.NullOr(Portfolio.Composition.fields.id) },
        Place: { entry: Portfolio.Entry.fields.id, asset: Schema.NullOr(Asset.Id) },
    }),
    RequestError,
    Draft,
    DraftLoad,
    RecoveryLoad,
    UploadDestination,
    PickedFile,
    UploadStatus,
    UploadItem,
    SaveDraftOutcome,
    DeleteAssetOutcome,
    DiscardUploadOutcome,
    LoadDraft: Command.make('Editor.LoadDraft', { args: {} }, () =>
        request(
            (api) => Effect.map(api.documents.draft({}), ({ body, headers }) => DraftLoad.Loaded({ draft: { portfolio: body.portfolio, saved: body.portfolio, assets: body.assets, revision: headers['draft-etag'] } })),
            (error) => DraftLoad.Failed({ error }),
        ),
    ),
    SaveDraft: Command.make('Editor.SaveDraft', { args: Struct.omit(SaveDraftOutcome.cases.Saved.fields, ['_tag']) }, ({ portfolio, assets, revision, publish }) =>
        request(
            (api) =>
                encodePortfolio(portfolio).pipe(
                    Effect.flatMap((payload) => (publish ? api.documents.publish : api.documents.save)({ payload, headers: { 'if-match': revision } })),
                    Effect.map(({ headers }) => SaveDraftOutcome.Saved({ portfolio, assets, revision: headers['draft-etag'], publish })),
                ),
            (error) => SaveDraftOutcome.Failed({ error, portfolio }),
        ),
    ),
    DeleteAsset: Command.make('Editor.DeleteAsset', { args: { id: Asset.Id } }, ({ id }) =>
        request(
            (api) => Effect.as(api.assets.delete({ params: { id } }), DeleteAssetOutcome.cases.Deleted.make({ id })),
            (error) => DeleteAssetOutcome.cases.Failed.make({ error }),
        ),
    ),
    LoadRecovery: Command.make('Editor.LoadRecovery', { args: {} }, () =>
        request(
            (api) => Effect.map(api.assets.recovery({}), (uploads) => RecoveryLoad.Loaded({ uploads })),
            (error) => RecoveryLoad.Failed({ error }),
        ),
    ),
    DiscardUpload: Command.make('Editor.DiscardUpload', { args: { upload: Api.Recovery } }, ({ upload }) =>
        request(
            (api) => Effect.as(api.assets.discard({ params: { id: upload.id } }), DiscardUploadOutcome.cases.Discarded.make({ upload })),
            (error) => DiscardUploadOutcome.cases.Failed.make({ upload, error }),
        ),
    ),
    entered: (input: string) => Option.getOrUndefined(Option.liftPredicate(input, String.isNonEmpty)),
    updateEntry: (id: (typeof Portfolio.Entry)['Type']['id'], update: (entry: (typeof Portfolio.Entry)['Type']) => (typeof Portfolio.Entry)['Type']) =>
        updatePortfolio(
            Optic.id<Portfolio>()
                .key('entries')
                .modify(Array.map((item) => (item.id === id ? update(item) : item))),
        ),
    updatePortfolio,
    updateHero: (placement: typeof Placement.Type | undefined) => updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey('hero'), placement)),
    destinationKey: UploadDestination.match({ Library: () => 'library', Hero: () => 'hero', Entry: ({ id }) => id }),
    isPendingUpload,
    pendingAsset: (status: typeof UploadStatus.Type) => UploadStatus.matchOrElse(status, { Uploading: ({ asset }) => Option.some(asset), Saving: ({ asset }) => Option.some(asset), Failed: ({ asset }) => Option.fromNullOr(asset) }, Option.none),
    isPendingHero: (uploads: readonly UploadItem[], excludeId?: string): boolean => uploads.some((item) => item.id !== excludeId && isPendingUpload(item) && item.destination._tag === 'Hero'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorState };
