import { layerLocalStorage } from '@effect/platform-browser/BrowserKeyValueStore';
import { Array, Effect, Equal, Function, Match, Optic, Option, Result, Schema, SchemaIssue, Stream, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, type HttpClientError } from 'effect/http';
import { type HttpApi, HttpApiClient, type HttpApiEndpoint, type HttpApiGroup } from 'effect/http-api';
import { KeyValueStore } from 'effect/persistence';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const EDITS = 'portfolio/draft';

// --- [TYPES] ---------------------------------------------------------------------------

const RequestError = Schema.TaggedUnion({
    SchemaError: { issue: Schema.declare(SchemaIssue.isIssue, { expected: 'SchemaIssue' }) },
    PreconditionFailed: { revision: Api.Refusal.cases.PreconditionFailed.fields.revision },
    UploadRefused: {},
    Unauthorized: {},
    Forbidden: {},
    NotFound: {},
    Conflict: {},
    ServiceUnavailable: {},
    HttpClientError: {},
});

const Remote = <F extends Schema.Struct.Fields>(loaded: F) => UiSchema.TaggedEnum({ Loading: {}, Loaded: loaded, Failed: { error: RequestError } });

const UploadDestination = Schema.TaggedUnion({ Library: {}, Hero: {}, Entry: { id: Portfolio.Entry.fields.id } });

const UploadStatus = Schema.TaggedUnion({
    Queued: {},
    Waiting: {},
    Converting: { progress: Schema.Finite },
    Reading: {},
    Uploading: { uploaded: Schema.ByteSize, total: Schema.ByteSize },
    Saving: {},
    Done: { assetId: Asset.Id, compositions: Schema.Array(Portfolio.Composition.fields.id) },
    Failed: { message: Schema.String },
});

const UploadItem = Schema.Struct({ id: Asset.Id, file: Schema.declare((input): input is File => input instanceof File), destination: UploadDestination, status: UploadStatus });

const assetCodec: Schema.Codec<typeof Asset.Type> = Schema.toType(Asset);
const Inspection = Schema.Union([UploadStatus.cases.Converting, UploadStatus.cases.Reading, Schema.TaggedStruct('Inspected', { asset: assetCodec, files: Schema.ReadonlyMap(Schema.String, Schema.instanceOf(Blob)) })]).pipe(Schema.toTaggedUnion('_tag'));

const portfolioCodec: Schema.Codec<Portfolio> = Schema.toType(Portfolio);
const assetsCodec: Schema.Codec<typeof Asset.Library.schema.Type> = Schema.toType(Asset.Library.schema);

const Draft = Schema.Struct({ portfolio: portfolioCodec, saved: portfolioCodec, assets: assetsCodec, revision: Schema.Natural });

const DraftLoad = Remote({ draft: Draft });

const RecoveryLoad = Remote({ uploads: Schema.Array(Api.IncompleteUpload) });

const SaveDraftOutcome = UiSchema.TaggedEnum({ Saved: { portfolio: portfolioCodec, assets: assetsCodec, revision: Schema.Natural, publish: Schema.Boolean }, Failed: { error: RequestError, portfolio: portfolioCodec } });

const DeleteAssetOutcome = Schema.TaggedUnion({ Deleted: { id: Asset.Id }, Failed: { error: RequestError } });

const RestoredEdits = Schema.Struct({ draft: Draft, conflict: Schema.NullOr(RequestError) });

const UnsavedEdits = Schema.Struct({ portfolio: Portfolio.Stored, revision: Schema.Natural });

const DiscardUploadOutcome = Schema.TaggedUnion({ Discarded: { upload: Api.IncompleteUpload }, Failed: { upload: Api.IncompleteUpload, error: RequestError } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = HttpApiClient.make(Api);

const toRequestError = Match.type<(typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError>().pipe(
    Match.tag('SchemaError', ({ issue }) => RequestError.cases.SchemaError.make({ issue })),
    Match.tag('PlacementConflict', ({ placements }) =>
        RequestError.cases.SchemaError.make({
            issue: new SchemaIssue.Composite(
                Portfolio.Stored.ast,
                Array.map(placements, ({ path }) => new SchemaIssue.Pointer(path, new SchemaIssue.InvalidValue({ message: 'File missing from library or of another type. Remove its placement or upload it again' }))),
            ),
        }),
    ),
    Match.tag('PreconditionFailed', (refusal) => refusal),
    Match.orElse(({ _tag }) => ({ _tag })),
);

const request = <A, B>(run: (api: Effect.Success<typeof client>) => Effect.Effect<A, Parameters<typeof toRequestError>[0]>, onFailure: (error: typeof RequestError.Type) => B) =>
    client.pipe(
        Effect.flatMap(run),
        Effect.catch((error) => Effect.succeed(onFailure(toRequestError(error)))),
        Effect.provide(FetchHttpClient.layer),
    );

const updatePortfolio =
    (update: (portfolio: Portfolio) => Portfolio) =>
    (draft: typeof Draft.Type): typeof Draft.Type => ({ ...draft, portfolio: update(draft.portfolio) });

const isPendingUpload = ({ status }: typeof UploadItem.Type): boolean => !UploadStatus.guards.Done(status);

const encodePortfolio = Schema.encodeEffect(Portfolio);
const decodePortfolio = Schema.decodeEffect(Portfolio);

const unsavedEdits = <A, E>(use: (store: KeyValueStore.SchemaStore<typeof UnsavedEdits>) => Effect.Effect<A, E>) =>
    KeyValueStore.KeyValueStore.use((store) => use(KeyValueStore.toSchemaStore(store, UnsavedEdits))).pipe(
        Effect.provide(layerLocalStorage),
        Effect.catchDefect((cause) => Effect.fail(new KeyValueStore.KeyValueStoreError({ method: 'open', message: 'Browser refuses storage', cause }))),
    );
const dropEdits = Effect.ignore(
    unsavedEdits(({ remove }) => remove(EDITS)),
    { log: 'Warn' },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorState = {
    Tab: Schema.Literals(['entries', 'files', 'profile']),
    EntryField: Schema.Literals(['title', 'year', 'location', 'description', 'role', 'credits']),
    ProfileField: Schema.Literals(['name', 'introduction', 'email']),
    EntriesPage: Schema.TaggedUnion({ List: { lastOpenedId: Schema.NullOr(Portfolio.Entry.fields.id) }, Entry: { entryId: Portfolio.Entry.fields.id, compositionId: Schema.NullOr(Portfolio.Composition.fields.id) }, Picker: { entryId: Portfolio.Entry.fields.id, assetId: Schema.NullOr(Asset.Id) } }),
    RequestError,
    Draft,
    DraftLoad,
    RecoveryLoad,
    UploadDestination,
    UploadStatus,
    UploadItem,
    Inspection,
    SaveDraftOutcome,
    DeleteAssetOutcome,
    DiscardUploadOutcome,
    RestoredEdits,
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
                    Effect.tap(dropEdits),
                    Effect.map(({ headers }) => SaveDraftOutcome.Saved({ portfolio, assets, revision: headers['draft-etag'], publish })),
                ),
            (error) => SaveDraftOutcome.Failed({ error, portfolio }),
        ),
    ),
    KeepEdits: Mount.make('Editor.KeepEdits', { args: { draft: Schema.NullOr(Draft) } }, (_node, _initial, changes) =>
        changes.pipe(
            Stream.runForEach(({ draft }) =>
                draft === null || draft.portfolio === draft.saved
                    ? Effect.void
                    : encodePortfolio(draft.portfolio).pipe(
                          Effect.flatMap((portfolio) => unsavedEdits(({ set }) => set(EDITS, { portfolio, revision: draft.revision }))),
                          Effect.ignore({ log: 'Warn' }),
                      ),
            ),
            Effect.as(Component.noop),
        ),
    ),
    RestoreEdits: Command.make('Editor.RestoreEdits', { args: { draft: Draft } }, ({ draft }) =>
        Effect.gen(function* () {
            const { portfolio, revision } = yield* Effect.flatMap(
                unsavedEdits(({ get }) => get(EDITS)),
                Effect.fromOption,
            );
            const edited = yield* Effect.provideService(decodePortfolio(portfolio), Asset.Library, draft.assets).pipe(Effect.result);
            return Result.match(edited, {
                onFailure: ({ issue }) => RestoredEdits.make({ draft, conflict: RequestError.cases.SchemaError.make({ issue }) }),
                onSuccess: (restored) => (Equal.equals(restored, draft.saved) ? null : RestoredEdits.make({ draft: { ...draft, portfolio: restored, revision }, conflict: revision === draft.revision ? null : RequestError.cases.PreconditionFailed.make({ revision: draft.revision }) })),
            });
        }).pipe(Effect.orElseSucceed(() => null)),
    ),
    DropEdits: Command.make('Editor.DropEdits', { args: {} }, () => Effect.as(dropEdits, Component.noop)),
    MakeIds: Command.make('Editor.MakeIds', { args: { count: Schema.Int } }, ({ count }) =>
        SecureRandom.SecureRandom.use((random) =>
            Effect.forEach(
                Array.makeBy(count, () => random.uuidV7()),
                Function.identity,
            ),
        ).pipe(Effect.provide(SecureRandom.layerWebCrypto)),
    ),
    DeleteAsset: Command.make('Editor.DeleteAsset', { args: { id: Asset.Id } }, ({ id }) =>
        request(
            (api) => Effect.as(api.assets.delete({ params: { id } }), DeleteAssetOutcome.cases.Deleted.make({ id })),
            (error) => DeleteAssetOutcome.cases.Failed.make({ error }),
        ),
    ),
    LoadIncompleteUploads: Command.make('Editor.LoadIncompleteUploads', { args: {} }, () =>
        request(
            (api) => Effect.map(api.assets.incomplete({}), (uploads) => RecoveryLoad.Loaded({ uploads })),
            (error) => RecoveryLoad.Failed({ error }),
        ),
    ),
    DiscardUpload: Command.make('Editor.DiscardUpload', { args: { upload: Api.IncompleteUpload } }, ({ upload }) =>
        request(
            (api) => Effect.as(api.assets.discard({ params: { id: upload.id } }), DiscardUploadOutcome.cases.Discarded.make({ upload })),
            (error) => DiscardUploadOutcome.cases.Failed.make({ upload, error }),
        ),
    ),
    nonEmptyText: (input: string) => Option.getOrUndefined(Option.liftPredicate(input, String.isNonEmpty)),
    updateEntry: (id: Portfolio['entries'][number]['id'], update: (entry: Portfolio['entries'][number]) => Portfolio['entries'][number]) =>
        updatePortfolio(
            Optic.id<Portfolio>()
                .key('entries')
                .modify(Array.map((entry) => (entry.id === id ? update(entry) : entry))),
        ),
    updatePortfolio,
    updateHero: (placement: typeof Placement.Type | undefined) => updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey('hero'), placement)),
    destinationKey: UploadDestination.match({ Library: () => 'library', Hero: () => 'hero', Entry: ({ id }) => id }),
    isPendingUpload,
    isPendingHero: (uploads: readonly (typeof UploadItem.Type)[], excludeId?: string): boolean => uploads.some((item) => item.id !== excludeId && isPendingUpload(item) && item.destination._tag === 'Hero'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorState };
