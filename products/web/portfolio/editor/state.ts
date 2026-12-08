import { Form } from '@rasm/web-ui/form';
import { Array, Effect, Match, Optic, Option, Predicate, Schema, String, Struct } from 'effect';
import { FetchHttpClient, type HttpClientError } from 'effect/http';
import { type HttpApi, HttpApiClient, type HttpApiEndpoint, type HttpApiGroup } from 'effect/http-api';
import { Command } from 'effect/ui';
import { Api, PlacementConflict, PreconditionFailed, Recovery } from '#/model/api';
import { AssetId, Assets } from '#/model/asset';
import { Composition, type Placement } from '#/model/placement';
import { Entry, Portfolio } from '#/model/portfolio';

// --- [MODELS] --------------------------------------------------------------------------

const RequestError = Schema.TaggedUnion({
    SchemaError: {
        lines: Schema.Array(Schema.Struct({ path: Schema.Array(Schema.Union([Schema.String, Schema.Int])), message: Schema.String })),
        fields: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    },
    PlacementConflict: { placements: Schema.Array(PlacementConflict.fields.placements.value) },
    PreconditionFailed: { revision: PreconditionFailed.fields.revision },
    UploadRefused: { message: Schema.String },
    Unauthorized: {},
    Forbidden: {},
    NotFound: {},
    Conflict: {},
    ServiceUnavailable: {},
    HttpClientError: {},
});

const Remote = <F extends Schema.Struct.Fields>(loaded: F) => Schema.TaggedUnion({ Loading: {}, Loaded: loaded, Failed: { error: RequestError } });

const Tab = Schema.Literals(['entries', 'files', 'profile']);

const EntryField = Schema.Literals(['title', 'year', 'location', 'description', 'role', 'credits']);

const ProfileField = Schema.Literals(['name', 'introduction', 'email']);

const Workspace = Schema.TaggedUnion({
    Entries: { last: Schema.NullOr(Entry.fields.id) },
    Entry: { entry: Entry.fields.id, composition: Schema.NullOr(Composition.fields.id) },
    Place: { entry: Entry.fields.id, asset: Schema.NullOr(AssetId) },
});

const UploadDestination = Schema.TaggedUnion({
    Library: {},
    Hero: {},
    Entry: { id: Entry.fields.id },
});

const PickedFile = Schema.declare((input): input is File => input instanceof File);

const UploadStatus = Schema.TaggedUnion({
    Queued: {},
    Reading: {},
    Uploading: { asset: AssetId, uploaded: Schema.ByteSize, total: Schema.ByteSize },
    Saving: { asset: AssetId },
    Done: { asset: AssetId, compositions: Schema.Array(Composition.fields.id) },
    Failed: { message: Schema.String, asset: Schema.NullOr(AssetId) },
});

class UploadItem extends Schema.Opaque<UploadItem>()(Schema.Struct({ id: Schema.String, file: PickedFile, destination: UploadDestination, status: UploadStatus })) {}

class Draft extends Schema.Opaque<Draft>()(
    Schema.Struct({
        portfolio: Schema.toType(Portfolio),
        saved: Schema.toType(Portfolio),
        assets: Schema.toType(Assets.schema),
        revision: Schema.Natural,
    }),
) {}

const DraftLoad = Remote({ draft: Draft });

const RecoveryLoad = Remote({ uploads: Schema.Array(Recovery) });

const SaveDraftOutcome = Schema.TaggedUnion({
    Saved: { portfolio: Schema.toType(Portfolio), assets: Schema.toType(Assets.schema), revision: Schema.Natural, publish: Schema.Boolean },
    Failed: { error: RequestError, portfolio: Schema.toType(Portfolio) },
});

const DeleteAssetOutcome = Schema.TaggedUnion({
    Deleted: { id: AssetId },
    Failed: { error: RequestError },
});

const DiscardUploadOutcome = Schema.TaggedUnion({
    Discarded: { upload: Recovery },
    Failed: { upload: Recovery, error: RequestError },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = HttpApiClient.make(Api);

const request = <A, B>(run: (api: Effect.Success<typeof client>) => Effect.Effect<A, (typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError>, failed: (error: typeof RequestError.Type) => B) =>
    client.pipe(
        Effect.flatMap(run),
        Effect.catch((error) =>
            Effect.succeed(
                failed(
                    Match.value(error).pipe(
                        Match.tag('SchemaError', ({ issue }) =>
                            RequestError.cases.SchemaError.make({ lines: Form.lines(issue).map(({ path, message }) => ({ path: path.map((segment) => (Predicate.isNumber(segment) && Number.isInteger(segment) ? segment : globalThis.String(segment))), message })), fields: Form.fieldErrors(issue) }),
                        ),
                        Match.tag('PlacementConflict', ({ placements }) => RequestError.cases.PlacementConflict.make({ placements })),
                        Match.tag('PreconditionFailed', ({ revision }) => RequestError.cases.PreconditionFailed.make({ revision })),
                        Match.tag('UploadRefused', ({ message }) => RequestError.cases.UploadRefused.make({ message })),
                        Match.orElse(({ _tag }) => ({ _tag })),
                    ),
                ),
            ),
        ),
        Effect.provide(FetchHttpClient.layer),
    );

const LoadDraft = Command.make('Editor.LoadDraft', { args: {} }, () =>
    request(
        (api) => Effect.map(api.documents.draft({}), ({ body, headers }) => DraftLoad.cases.Loaded.make({ draft: { portfolio: body.portfolio, saved: body.portfolio, assets: body.assets, revision: headers['draft-etag'] } })),
        (error) => DraftLoad.cases.Failed.make({ error }),
    ),
);

const SaveDraft = Command.make('Editor.SaveDraft', { args: Struct.omit(SaveDraftOutcome.cases.Saved.fields, ['_tag']) }, ({ portfolio, assets, revision, publish }) =>
    request(
        (api) =>
            Schema.encodeEffect(Portfolio)(portfolio).pipe(
                Effect.flatMap((payload) => (publish ? api.documents.publish : api.documents.save)({ payload, headers: { 'if-match': revision } })),
                Effect.map(({ headers }) => SaveDraftOutcome.cases.Saved.make({ portfolio, assets, revision: headers['draft-etag'], publish })),
            ),
        (error) => SaveDraftOutcome.cases.Failed.make({ error, portfolio }),
    ),
);

const DeleteAsset = Command.make('Editor.DeleteAsset', { args: { id: AssetId } }, ({ id }) =>
    request(
        (api) => Effect.as(api.assets.delete({ params: { id } }), DeleteAssetOutcome.cases.Deleted.make({ id })),
        (error) => DeleteAssetOutcome.cases.Failed.make({ error }),
    ),
);

const LoadRecovery = Command.make('Editor.LoadRecovery', { args: {} }, () =>
    request(
        (api) => Effect.map(api.assets.recovery({}), (uploads) => RecoveryLoad.cases.Loaded.make({ uploads })),
        (error) => RecoveryLoad.cases.Failed.make({ error }),
    ),
);

const DiscardUpload = Command.make('Editor.DiscardUpload', { args: { upload: Recovery } }, ({ upload }) =>
    request(
        (api) => Effect.as(api.assets.discard({ params: { id: upload.id } }), DiscardUploadOutcome.cases.Discarded.make({ upload })),
        (error) => DiscardUploadOutcome.cases.Failed.make({ upload, error }),
    ),
);

const entered = (input: string) => Option.getOrUndefined(Option.liftPredicate(input, String.isNonEmpty));

const updatePortfolio =
    (update: (portfolio: Portfolio) => Portfolio) =>
    (draft: Draft): Draft => ({ ...draft, portfolio: update(draft.portfolio) });

const updateEntry = (id: Entry['id'], update: (entry: Entry) => Entry) =>
    updatePortfolio(
        Optic.id<Portfolio>()
            .key('entries')
            .modify(Array.map((item) => (item.id === id ? update(item) : item))),
    );

const updateHero = (placement: typeof Placement.Type | undefined) => updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey('hero'), placement));

const destinationKey = UploadDestination.match({ Library: () => 'library', Hero: () => 'hero', Entry: ({ id }) => id });

const isPendingUpload = ({ status }: UploadItem): boolean => !UploadStatus.guards.Done(status);

const pendingAsset = (status: typeof UploadStatus.Type) => UploadStatus.matchOrElse(status, { Uploading: ({ asset }) => Option.some(asset), Saving: ({ asset }) => Option.some(asset), Failed: ({ asset }) => Option.fromNullOr(asset) }, Option.none);

const isPendingHero = (uploads: readonly UploadItem[], excludeId?: string): boolean => uploads.some((item) => item.id !== excludeId && isPendingUpload(item) && item.destination._tag === 'Hero');

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorState = {
    Tab,
    EntryField,
    ProfileField,
    Workspace,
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
    LoadDraft,
    SaveDraft,
    DeleteAsset,
    LoadRecovery,
    DiscardUpload,
    entered,
    updateEntry,
    updatePortfolio,
    updateHero,
    destinationKey,
    isPendingUpload,
    pendingAsset,
    isPendingHero,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorState };
