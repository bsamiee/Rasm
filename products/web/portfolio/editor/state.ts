import { SchemaValidation } from '@rasm/web-ui/validation/schema';
import { Array, Effect, Equivalence, Layer, Match, Optic, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { FetchHttpClient, type HttpClientError } from 'effect/http';
import { type HttpApi, HttpApiClient, type HttpApiEndpoint, type HttpApiGroup } from 'effect/http-api';
import { Command } from 'effect/ui';
import { Api, Recovery } from '#/model/api';
import { AssetId, Assets } from '#/model/asset';
import { Composition, type Placement } from '#/model/placement';
import { Entry, Portfolio, type PortfolioData } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

type RequestFailure = (typeof Api extends HttpApi.HttpApi<string, infer Groups> ? HttpApiEndpoint.Errors<HttpApiGroup.Endpoints<Groups>> : never) | HttpClientError.HttpClientError | Schema.SchemaError;

// --- [MODELS] --------------------------------------------------------------------------

const PathSegment = Schema.Union([Schema.String, Schema.Int]);
const IssueEntry = Schema.Struct({ path: Schema.Array(PathSegment), message: Schema.String });

const RequestError = Schema.TaggedUnion({
    SchemaError: {
        lines: Schema.Array(IssueEntry),
        fields: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    },
    PlacementConflict: {
        placements: Schema.Array(Schema.Struct({ path: Schema.Array(PathSegment), assetId: AssetId })),
    },
    PreconditionFailed: { revision: Schema.Natural },
    UploadRefused: { message: Schema.String },
    Unauthorized: {},
    Forbidden: {},
    NotFound: {},
    Conflict: {},
    ServiceUnavailable: {},
    HttpClientError: {},
});

const Tab = Schema.Literals(['entries', 'files', 'profile']);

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

const UploadStatus = Schema.Literals(['queued', 'reading', 'uploading', 'saving', 'done', 'failed']);

class UploadItem extends Schema.Opaque<UploadItem>()(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        type: Schema.String,
        size: Schema.Finite,
        destination: UploadDestination,
        status: UploadStatus,
        uploaded: Schema.Finite,
        total: Schema.Finite,
        error: Schema.NullOr(Schema.String),
        assetId: Schema.NullOr(AssetId),
        compositionIds: Schema.Array(Composition.fields.id),
    }),
) {}

class Draft extends Schema.Opaque<Draft>()(
    Schema.Struct({
        portfolio: Schema.toType(Portfolio),
        saved: Schema.toType(Portfolio),
        assets: Schema.toType(Assets.schema),
        revision: Schema.Natural,
    }),
) {}

const LoadDraftOutcome = Schema.TaggedUnion({
    Loaded: { draft: Draft },
    Failed: { error: RequestError },
});

const SaveDraftOutcome = Schema.TaggedUnion({
    Saved: { portfolio: Schema.toType(Portfolio), assets: Schema.toType(Assets.schema), revision: Schema.Natural, publish: Schema.Boolean },
    Failed: { error: RequestError, portfolio: Schema.toType(Portfolio) },
});

const DeleteAssetOutcome = Schema.TaggedUnion({
    Deleted: { id: AssetId },
    Failed: { error: RequestError },
});

const LoadRecoveryOutcome = Schema.TaggedUnion({
    Loaded: { uploads: Schema.Array(Recovery) },
    Failed: { error: RequestError },
});

const DiscardUploadOutcome = Schema.TaggedUnion({
    Discarded: { upload: Recovery },
    Failed: { upload: Recovery, error: RequestError },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const toPathSegments = (path: readonly PropertyKey[]): readonly (string | number)[] => path.map((segment) => (typeof segment === 'number' && Number.isInteger(segment) ? segment : globalThis.String(segment)));

const toRequestError = (error: RequestFailure): typeof RequestError.Type =>
    Match.value<RequestFailure>(error).pipe(
        Match.tag('SchemaError', ({ issue }) => {
            const rawLines = SchemaValidation.lines(issue);
            const deduped = Array.dedupeWith(
                rawLines.map((line) => ({ path: toPathSegments(line.path), message: line.message })),
                Equivalence.mapInput(Equivalence.String, ({ path, message }) => `${path.join('.')}:${message}`),
            );
            const fields = Record.map(SchemaValidation.fieldErrors(issue), (messages) => [...messages]);
            return { _tag: 'SchemaError' as const, lines: deduped, fields };
        }),
        Match.tag('PlacementConflict', ({ placements }) => ({ _tag: 'PlacementConflict' as const, placements })),
        Match.tag('PreconditionFailed', ({ revision }) => ({ _tag: 'PreconditionFailed' as const, revision })),
        Match.tag('UploadRefused', ({ message }) => ({ _tag: 'UploadRefused' as const, message })),
        Match.tag('Unauthorized', () => ({ _tag: 'Unauthorized' as const })),
        Match.tag('Forbidden', () => ({ _tag: 'Forbidden' as const })),
        Match.tag('NotFound', () => ({ _tag: 'NotFound' as const })),
        Match.tag('Conflict', () => ({ _tag: 'Conflict' as const })),
        Match.tag('ServiceUnavailable', () => ({ _tag: 'ServiceUnavailable' as const })),
        Match.tag('HttpClientError', () => ({ _tag: 'HttpClientError' as const })),
        Match.exhaustive,
    );

const entered = (input: string) => Option.getOrUndefined(Option.liftPredicate(input, String.isNonEmpty));

const updateEntry =
    (id: Entry['id'], update: (entry: Entry) => Entry) =>
    (draft: Draft): Draft => ({
        ...draft,
        portfolio: Optic.id<Portfolio>()
            .key('entries')
            .modify(Array.map((item) => (item.id === id ? update(item) : item)))(draft.portfolio),
    });

const updatePortfolio =
    (update: (portfolio: Portfolio) => Portfolio) =>
    (draft: Draft): Draft => ({
        ...draft,
        portfolio: update(draft.portfolio),
    });

const updateHero = (placement: typeof Placement.Type | undefined) => updatePortfolio(Optic.replace(Optic.id<Portfolio>().optionalKey('hero'), placement));

const placeBefore = (following: ReadonlySet<Composition['id']>, compositions: readonly Composition[]) => (current: readonly Composition[]) =>
    Array.flatten(
        Array.intersperse(
            Array.span(current, ({ id }) => !following.has(id)),
            compositions,
        ),
    );

const destinationKey = (target: typeof UploadDestination.Type): string =>
    UploadDestination.match(target, {
        Library: () => 'library',
        Hero: () => 'hero',
        Entry: ({ id }) => id,
    });

const isPendingUpload = ({ status }: UploadItem): boolean => status !== 'done';

const makeClient = HttpApiClient.make(Api);

const LoadDraft = Command.make('Editor.LoadDraft', { args: {} }, () =>
    Effect.gen(function* () {
        const api = yield* makeClient;
        const { body, headers } = yield* api.documents.draft({});
        return {
            _tag: 'Loaded' as const,
            draft: { portfolio: body.portfolio, saved: body.portfolio, assets: body.assets, revision: headers['draft-etag'] },
        };
    }).pipe(
        Effect.catch((error) => Effect.succeed({ _tag: 'Failed' as const, error: toRequestError(error) })),
        Effect.provide(FetchHttpClient.layer),
    ),
);

const SaveDraft = Command.make(
    'Editor.SaveDraft',
    {
        args: {
            portfolio: Schema.toType(Portfolio),
            assets: Schema.toType(Assets.schema),
            revision: Schema.Natural,
            publish: Schema.Boolean,
        },
    },
    ({ portfolio, assets, revision, publish }) =>
        Effect.gen(function* () {
            const api = yield* makeClient;
            const payload = yield* Schema.encodeEffect(Portfolio)(portfolio);
            const response = yield* (publish ? api.documents.publish : api.documents.save)({ payload, headers: { 'if-match': revision } });
            return { _tag: 'Saved' as const, portfolio, assets, revision: response.headers['draft-etag'], publish };
        }).pipe(
            Effect.catch((error) => Effect.succeed({ _tag: 'Failed' as const, error: toRequestError(error), portfolio })),
            Effect.provide(FetchHttpClient.layer),
        ),
);

const DeleteAsset = Command.make('Editor.DeleteAsset', { args: { id: AssetId } }, ({ id }) =>
    Effect.gen(function* () {
        const api = yield* makeClient;
        yield* api.assets.delete({ params: { id } });
        return { _tag: 'Deleted' as const, id };
    }).pipe(
        Effect.catch((error) => Effect.succeed({ _tag: 'Failed' as const, error: toRequestError(error) })),
        Effect.provide(FetchHttpClient.layer),
    ),
);

const LoadRecovery = Command.make('Editor.LoadRecovery', { args: {} }, () =>
    Effect.gen(function* () {
        const api = yield* makeClient;
        const uploads = yield* api.assets.recovery({});
        return { _tag: 'Loaded' as const, uploads };
    }).pipe(
        Effect.catch((error) => Effect.succeed({ _tag: 'Failed' as const, error: toRequestError(error) })),
        Effect.provide(FetchHttpClient.layer),
    ),
);

const DiscardUpload = Command.make('Editor.DiscardUpload', { args: { upload: Recovery } }, ({ upload }) =>
    Effect.gen(function* () {
        const api = yield* makeClient;
        yield* api.assets.discard({ params: { id: upload.id } });
        return { _tag: 'Discarded' as const, upload };
    }).pipe(
        Effect.catch((error) => Effect.succeed({ _tag: 'Failed' as const, upload, error: toRequestError(error) })),
        Effect.provide(FetchHttpClient.layer),
    ),
);

const toPortfolioData = (draft: Draft): typeof PortfolioData.Type => Struct.pick(draft, ['portfolio', 'assets']);

const isPendingHero = (uploads: readonly UploadItem[], excludeId?: string): boolean => uploads.some((item) => item.id !== excludeId && isPendingUpload(item) && item.destination._tag === 'Hero');

const hasLockedEntries = (uploads: readonly UploadItem[], keys: ReadonlySet<string>): boolean => uploads.some((item) => isPendingUpload(item) && item.destination._tag === 'Entry' && keys.has(item.destination.id));

const activeNotice = (value: string | null | undefined) => Predicate.isNotNullish(value) && String.isNonEmpty(value);

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorState = {
    Tab,
    Workspace,
    RequestError,
    Draft,
    UploadDestination,
    UploadStatus,
    UploadItem,
    LoadDraftOutcome,
    SaveDraftOutcome,
    DeleteAssetOutcome,
    LoadRecoveryOutcome,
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
    placeBefore,
    destinationKey,
    isPendingUpload,
    isPendingHero,
    hasLockedEntries,
    toPortfolioData,
    activeNotice,
    clientLayer: Layer.merge(FetchHttpClient.layer, Layer.empty),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditorState };
