import { layerLocalStorage } from '@effect/platform-browser/BrowserKeyValueStore';
import { Array, Effect, Equal, Match, Optic, Option, Result, Schema, SchemaIssue, Stream, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, type HttpClientError } from 'effect/http';
import { type HttpApi, HttpApiClient, type HttpApiEndpoint, type HttpApiGroup } from 'effect/http-api';
import { KeyValueStore } from 'effect/persistence';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Api } from '#/model/api';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const EDITS = 'portfolio/draft';

// --- [TYPES] ---------------------------------------------------------------------------

const RequestError = Schema.TaggedUnion({ SchemaError: Schema.StandardSchemaV1FailureResult.fields, PreconditionFailed: { revision: Api.Refusal.cases.PreconditionFailed.fields.revision }, UploadRefused: {}, Unauthorized: {}, Forbidden: {}, NotFound: {}, Conflict: {}, ServiceUnavailable: {}, HttpClientError: {} });

const Remote = <F extends Schema.Struct.Fields>(loaded: F) => UiSchema.TaggedEnum({ Loading: {}, Loaded: loaded, Failed: { error: RequestError } });

const UploadDestination = Schema.TaggedUnion({ Library: {}, Hero: {}, Entry: { id: Portfolio.Entry.fields.id } });

const UploadProgress = { Converting: { progress: Schema.Finite }, Reading: {}, Uploading: { uploaded: Schema.ByteSize, total: Schema.ByteSize }, Saving: {}, Failed: { message: Schema.String } };

const UploadStatus = Schema.TaggedUnion({ ...UploadProgress, Queued: {}, Waiting: {}, Done: { compositions: Schema.Array(Portfolio.Composition.fields.id) } });

const UploadItem = Schema.Struct({ id: Asset.Id, file: Schema.File, destination: UploadDestination, status: UploadStatus });

const Inspection = Schema.Union([UploadStatus.cases.Converting, UploadStatus.cases.Reading, Schema.TaggedStruct('Inspected', { asset: Schema.revealCodec(Schema.toType(Asset)), files: Schema.ReadonlyMap(Schema.String, Schema.instanceOf(Blob)) })]).pipe(Schema.toTaggedUnion('_tag'));

const Compositions: Schema.Codec<readonly (typeof Portfolio.Composition.Type)[]> = Portfolio.Composition.pipe(Schema.toType, Schema.Array);

const portfolioCodec = Schema.revealCodec(Schema.toType(Portfolio));

const Draft = Schema.Struct({ portfolio: portfolioCodec, saved: portfolioCodec, assets: Schema.revealCodec(Schema.toType(Asset.Library.schema)), revision: Schema.Natural });

const DraftLoad = Remote({ draft: Draft, conflict: Schema.optionalKey(RequestError) });

const RecoveryLoad = Remote({ uploads: Schema.Array(Api.IncompleteUpload) });

const SaveDraftOutcome = UiSchema.TaggedEnum({ Saved: { ...Struct.omit(Draft.fields, ['saved']), publish: Schema.Boolean }, Failed: { error: RequestError, portfolio: portfolioCodec } });

const DeleteAssetOutcome = Schema.TaggedUnion({ Deleted: { id: Asset.Id }, Failed: { error: RequestError } });

const UnsavedEdits = Schema.Struct({ portfolio: Portfolio.Stored, revision: Schema.Natural });

const DiscardUploadOutcome = Schema.TaggedUnion({ Discarded: { upload: Api.IncompleteUpload }, Failed: { upload: Api.IncompleteUpload, error: RequestError } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = HttpApiClient.make(Api);

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

const toRequestError = Match.type<(typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError>().pipe(
    Match.tag('SchemaError', ({ issue }) => RequestError.cases.SchemaError.make(formatIssue(issue))),
    Match.tag('PlacementConflict', ({ placements }) => RequestError.cases.SchemaError.make({ issues: placements.map(({ path }) => ({ path, message: 'File missing from library or of another type. Remove its placement or upload it again' })) })),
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

const entries = Optic.id<Portfolio>().key('entries');
const updateEntries = (update: (values: Portfolio['entries']) => Portfolio['entries']) => updatePortfolio(entries.modify(update));
const updateEntry = (id: typeof Portfolio.Entry.fields.id.Type, update: (entry: typeof Portfolio.Entry.Type) => typeof Portfolio.Entry.Type) => updateEntries(Array.map((entry) => (entry.id === id ? update(entry) : entry)));

const compose = (placements: readonly (typeof Placement.Type)[]) =>
    SecureRandom.SecureRandom.use((random) => Effect.forEach(placements, (placement) => Effect.map(random.uuidV7(), (id) => Portfolio.Composition.make({ id: Portfolio.Composition.fields.id.make(id), items: [placement] })))).pipe(Effect.provide(SecureRandom.layerWebCrypto));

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

const restoreEdits = (draft: typeof Draft.Type) =>
    Effect.gen(function* () {
        const { portfolio, revision } = yield* Effect.flatMap(
            unsavedEdits(({ get }) => get(EDITS)),
            Effect.fromOption,
        );
        const restored = yield* Effect.result(Effect.provideService(decodePortfolio(portfolio), Asset.Library, draft.assets));
        return Result.match(restored, {
            onFailure: ({ issue }) => DraftLoad.Loaded({ draft, conflict: RequestError.cases.SchemaError.make(formatIssue(issue)) }),
            onSuccess: (value) => (Equal.equals(value, draft.saved) ? DraftLoad.Loaded({ draft }) : DraftLoad.Loaded({ draft: { ...draft, portfolio: value, revision }, ...(revision !== draft.revision && { conflict: RequestError.cases.PreconditionFailed.make({ revision: draft.revision }) }) })),
        });
    }).pipe(Effect.orElseSucceed(() => DraftLoad.Loaded({ draft })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorState = {
    Tab: Schema.Literals(['entries', 'files', 'profile']),
    EntryField: Schema.Literals(Struct.keys(Struct.omit(Portfolio.Entry.fields, ['id', 'kind', 'cover', 'compositions']))),
    ProfileField: Schema.Literals(Struct.keys(Struct.omit(Portfolio.fields, ['hero', 'entries']))),
    EntriesPage: Schema.TaggedUnion({
        List: { lastOpenedId: Schema.NullOr(Portfolio.Entry.fields.id) },
        Entry: { entryId: Portfolio.Entry.fields.id, compositionId: Schema.NullOr(Portfolio.Composition.fields.id) },
        Picker: { entryId: Portfolio.Entry.fields.id, assetId: Schema.NullOr(Asset.Id), order: Schema.Array(Schema.String) },
    }),
    RequestError,
    Draft,
    Compositions,
    DraftLoad,
    RecoveryLoad,
    UploadDestination,
    UploadStatus,
    UploadProgress,
    canRemove: UploadStatus.isAnyOf(['Queued', 'Failed', 'Done']),
    UploadItem,
    Inspection,
    SaveDraftOutcome,
    DeleteAssetOutcome,
    DiscardUploadOutcome,
    LoadDraft: Command.make('Editor.LoadDraft', { args: { restore: Schema.Boolean } }, ({ restore }) =>
        request(
            (api) =>
                Effect.flatMap(api.documents.draft({}), ({ body, headers }) => {
                    const draft = { ...body, saved: body.portfolio, revision: headers['draft-etag'] };
                    return restore ? restoreEdits(draft) : Effect.as(dropEdits, DraftLoad.Loaded({ draft }));
                }),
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
    MakeId: Command.make('Editor.MakeId', {}, () => SecureRandom.SecureRandom.use((random) => random.uuidV7()).pipe(Effect.provide(SecureRandom.layerWebCrypto))),
    compose,
    Compose: Command.make('Editor.Compose', { args: { placements: Schema.Array(Schema.toType(Placement)) } }, ({ placements }) => compose(placements)),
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
    updateCompositions: (id: typeof Portfolio.Entry.fields.id.Type, update: (values: typeof Compositions.Type) => typeof Compositions.Type) => updateEntry(id, Struct.evolve({ compositions: update })),
    updateEntries,
    updateEntry,
    updatePortfolio,
    updateHero: (placement: typeof Placement.Type | undefined) => updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey('hero'), placement)),
    isPendingUpload,
    isPendingHero: (uploads: readonly (typeof UploadItem.Type)[], excludeId?: string): boolean => uploads.some((item) => item.id !== excludeId && isPendingUpload(item) && item.destination._tag === 'Hero'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorState };
