import { readZipEntry } from '@rasm/nx/zip';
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

class Manifest extends Schema.Opaque<Manifest>()(
    Schema.Struct({
        manifest_version: Schema.Literal(3),
        version: Schema.String,
        version_name: Schema.optionalKey(Schema.String),
        icons: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

const ManifestJson = Schema.fromJsonString(Manifest);
const ChromePart = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: MAX_CHROME_PART }));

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

const decodeManifest = (text: string, file: string) => Schema.decodeEffect(ManifestJson)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const decodeManifestValue = (value: unknown, file: string) => Schema.decodeUnknownEffect(Manifest)(value).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const decodeStore = (text: string, file: string) => Schema.decodeEffect(Store, { onExcessProperty: 'error' })(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));

const parseChromeParts = (version: string): Option.Option<readonly [number, number, number, number]> =>
    Option.liftPredicate(version, (value) => CHROME_VERSION_PATTERN.test(value)).pipe(
        Option.map((value) => value.split('.').map(Number)),
        Option.filter((raw) => raw.every(Schema.is(ChromePart))),
        Option.map(([a = 0, b = 0, c = 0, d = 0]) => [a, b, c, d] as const),
    );

const readDisplayVersion = (manifest: Manifest): string => manifest.version_name ?? manifest.version;

const readArchiveManifest = (archive: string) =>
    readZipEntry(archive, MANIFEST_FILE).pipe(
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

type Chrome = { readonly Manifest: Manifest };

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
    readArchiveManifest,
    fetchStoreStatus,
    summarizeStatus,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Chrome };
