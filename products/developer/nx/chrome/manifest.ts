import { ZipFile } from 'node:zlib';
import { Array, Cause, Effect, Option, Order, Predicate, Schema, Struct } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST_FILE = 'manifest.json';
const STORE_FILE = 'store.json';
const DASHBOARD = 'https://chrome.google.com/webstore/devconsole';
const API_ORIGIN = 'https://chromewebstore.googleapis.com';
const DEFAULT_CREDENTIAL = 'CHROME_WEB_STORE_TOKEN';
const DEFAULT_PUBLISHER = 'CHROME_WEB_STORE_PUBLISHER';
const MAX_CHROME_PART = 65_535;
const CHROME_VERSION_PATTERN = /^\d+(?:\.\d+){0,3}$/u;
const ORDER_PARTS = Order.Tuple([Order.Number, Order.Number, Order.Number, Order.Number]);

// --- [MODELS] --------------------------------------------------------------------------

const ManifestFields = Schema.Struct({
    manifest_version: Schema.Literal(3),
    version: Schema.String,
    version_name: Schema.optionalKey(Schema.String),
    icons: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

const Manifest = Schema.fromJsonString(ManifestFields);

const DataCategory = Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content']);

const Store = Schema.fromJsonString(
    Schema.Struct({
        item: Schema.optionalKey(Schema.String),
        category: Schema.String,
        description: Schema.String,
        purpose: Schema.String,
        justifications: Schema.Record(Schema.String, Schema.String),
        data: Schema.Array(DataCategory),
    }),
);

const Revision = Schema.Struct({
    state: Schema.String,
    distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Schema.String })),
}).pipe(Schema.optionalKey);

const Ended = Schema.Literals(['REJECTED', 'CANCELLED']);
const Flag = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));

class Status extends Schema.Opaque<Status>()(
    Schema.Struct({
        publishedItemRevisionStatus: Revision,
        submittedItemRevisionStatus: Revision,
        takenDown: Flag,
        warned: Flag,
        lastAsyncUploadState: Schema.optionalKey(Schema.String),
    }),
) {}

const Upload = Schema.Struct({
    uploadState: Schema.optionalKey(Schema.String),
});

const Submitted = Schema.Struct({
    state: Schema.String,
    warningInfo: Schema.Struct({
        warnings: Schema.Array(Schema.Struct({ description: Schema.String })),
    }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ warnings: [] }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = (text: string, file: string) => Schema.decodeEffect(Manifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const decodeManifestValue = (value: unknown, file: string) => Schema.decodeUnknownEffect(ManifestFields)(value).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const decodeStore = (text: string, file: string) => Schema.decodeEffect(Store, { onExcessProperty: 'error' })(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const parseChromeParts = (version: string): Option.Option<readonly [number, number, number, number]> => {
    if (!CHROME_VERSION_PATTERN.test(version)) {
        return Option.none();
    }
    const raw = version.split('.').map(Number);
    if (raw.some((part) => !Number.isInteger(part) || part < 0 || part > MAX_CHROME_PART)) {
        return Option.none();
    }
    const [a = 0, b = 0, c = 0, d = 0] = raw;
    return Option.some([a, b, c, d] as const);
};

const readDisplayVersion = (manifest: typeof Manifest.Type): string => manifest.version_name ?? manifest.version;

const normalizeArchivePath = (entry: string): string => entry.replaceAll('\\', '/').replace(/^(?:\.\/|\/)+/u, '');

const matchesArchiveMember = (entryPath: string, member: string): boolean => {
    const normalized = normalizeArchivePath(entryPath);
    const target = normalizeArchivePath(member);
    return normalized === target || (normalized.endsWith(`/${target}`) && !normalized.slice(0, -target.length - 1).includes('/'));
};

const extractArchiveEntry = Effect.fnUntraced(function* (archivePath: string, member: string) {
    const unreadable = (cause: unknown) => new Cause.UnknownError(cause, `${archivePath} does not read as a zip archive`);
    const archive = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archivePath), catch: unreadable }));
    const matched = yield* Effect.fromNullishOr(archive.keys().find((entryPath) => matchesArchiveMember(entryPath, member))).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${archivePath} contains no ${member}`)));
    const entry = yield* Effect.try({ try: () => archive.getSync(matched), catch: unreadable });
    return yield* Effect.tryPromise({ try: () => entry.content(), catch: unreadable });
}, Effect.scoped);

const readArchiveManifest = (archive: string) =>
    extractArchiveEntry(archive, MANIFEST_FILE).pipe(
        Effect.map((bytes) => new TextDecoder().decode(bytes)),
        Effect.flatMap((text) => decodeManifest(text, `${archive}/${MANIFEST_FILE}`)),
    );

const fetchStoreStatus = (publisher: string, item: string, token: string, origin = API_ORIGIN) =>
    Effect.flatMap(HttpClient.HttpClient, (client) => {
        const api = client.pipe(HttpClient.mapRequest(HttpClientRequest.bearerToken(token)), HttpClient.filterStatusOk);
        return Effect.flatMap(api.get(`${origin}/v2/publishers/${encodeURIComponent(publisher)}/items/${encodeURIComponent(item)}:fetchStatus`), HttpClientResponse.schemaBodyJson(Status));
    }).pipe(Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response }, error) => Effect.flatMap(response.text, (answer) => new Cause.UnknownError(error, answer))));

const highestChromeVersion = (versions: readonly string[]): string | null =>
    Array.match(Array.getSomes(versions.map((version) => Option.map(parseChromeParts(version), (parts) => ({ version, parts })))), {
        onEmpty: () => versions[0] ?? null,
        onNonEmpty: (parsed) => Array.max(parsed, Order.mapInput(ORDER_PARTS, Struct.get('parts'))).version,
    });

const summarizeStatus = ({ publishedItemRevisionStatus, submittedItemRevisionStatus, takenDown, warned }: Status) => {
    const revisions = [publishedItemRevisionStatus, submittedItemRevisionStatus].filter(Predicate.isNotUndefined);
    const liveVersions = revisions.filter(({ state }) => !Schema.is(Ended)(state)).flatMap(({ distributionChannels }) => distributionChannels.map(Struct.get('crxVersion')));
    const flags = [...(takenDown ? ['takenDown'] : []), ...(warned ? ['warned'] : [])];
    const state = [...revisions.map((revision) => `${revision.distributionChannels.map(Struct.get('crxVersion')).join(' ')} ${revision.state}`), ...flags].join(', ') || 'no version';
    return { liveVersions, latestVersion: highestChromeVersion(liveVersions), state };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Chrome = {
    MANIFEST_FILE,
    STORE_FILE,
    DASHBOARD,
    API_ORIGIN,
    DEFAULT_CREDENTIAL,
    DEFAULT_PUBLISHER,
    MAX_CHROME_PART,
    ORDER_PARTS,
    Manifest,
    DataCategory,
    Upload,
    Submitted,
    decodeManifest,
    decodeManifestValue,
    decodeStore,
    parseChromeParts,
    readDisplayVersion,
    extractArchiveEntry,
    readArchiveManifest,
    fetchStoreStatus,
    summarizeStatus,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chrome };
