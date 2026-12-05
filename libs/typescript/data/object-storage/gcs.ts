import { type File, type GetFilesResponse, Storage, type StorageOptions } from '@google-cloud/storage';
import { ByteSize, Config, DateTime, Duration, Effect, Function, Option, Stream } from 'effect';
import { type GcsFileMetadata, type GcsSignedUrlConfig, type GcsStorage, gcsStore } from 'partial-content/gcs';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface GcsConfig {
    readonly bucket: string;
    readonly storage?: Storage;
    readonly options?: StorageOptions;
    readonly digestMetadataKey?: string;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPIRY = Duration.minutes(15);

// --- [OPERATIONS] ----------------------------------------------------------------------

const gcsError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const code = Error.isError(cause) && 'code' in cause ? cause.code : undefined;
        if (code === 404 || code === '404') {
            return StorageError.of({ reason: { _tag: 'NotFound' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (code === 412 || code === '412') {
            return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (code === 401 || code === 403 || code === '401' || code === '403') {
            return StorageError.of({ reason: { _tag: 'AccessDenied' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (code === 429 || code === 503 || code === '429' || code === '503') {
            return StorageError.of({ reason: { _tag: 'Throttled', retryAfter: Option.none() }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        return StorageError.of({ reason: { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const stringMetadata = (raw: Readonly<Record<string, string | number | boolean | null>> | undefined): Record<string, string> | undefined =>
    raw === undefined ? undefined : Object.fromEntries(Object.entries(raw).flatMap(([name, value]) => (typeof value === 'string' ? [[name, value] as const] : [])));
const fileInfo = (
    key: string,
    metadata: {
        readonly size?: string | number | undefined;
        readonly contentType?: string | undefined;
        readonly etag?: string | undefined;
        readonly updated?: string | undefined;
        readonly contentEncoding?: string | undefined;
        readonly metadata?: Readonly<Record<string, string | number | boolean | null>> | undefined;
    },
    digestMetadataKey?: string,
): ObjectInfo => {
    const custom = stringMetadata(metadata.metadata);
    const digest = digestMetadataKey === undefined ? undefined : custom?.[digestMetadataKey];
    const lastModified = metadata.updated === undefined ? undefined : Option.getOrUndefined(DateTime.make(metadata.updated));
    return {
        key,
        size: ByteSize.bytes(Number(metadata.size ?? 0)),
        ...(metadata.contentType === undefined ? {} : { contentType: metadata.contentType }),
        ...(metadata.etag === undefined ? {} : { etag: metadata.etag }),
        ...(lastModified === undefined ? {} : { lastModified }),
        ...(metadata.contentEncoding === undefined ? {} : { contentEncoding: metadata.contentEncoding }),
        ...(digest === undefined ? {} : { digest }),
        ...(custom === undefined ? {} : { metadata: custom }),
    };
};
const gcsAdapter = (storage: Storage): GcsStorage => ({
    bucket: (name) => ({
        file: (key, opts) => {
            const file = storage.bucket(name).file(key, opts);
            return {
                getMetadata: (): Promise<[GcsFileMetadata]> =>
                    file.getMetadata().then(([meta]) => {
                        const custom = stringMetadata(meta.metadata);
                        return [
                            {
                                size: String(meta.size ?? 0),
                                ...(meta.etag === undefined ? {} : { etag: meta.etag }),
                                ...(meta.generation === undefined ? {} : { generation: meta.generation }),
                                ...(meta.updated === undefined ? {} : { updated: meta.updated }),
                                ...(meta.contentEncoding === undefined ? {} : { contentEncoding: meta.contentEncoding }),
                                ...(custom === undefined ? {} : { metadata: custom }),
                            },
                        ];
                    }),
                createReadStream: (readOpts) => file.createReadStream(readOpts),
                getSignedUrl: (cfg: GcsSignedUrlConfig) => file.getSignedUrl(cfg),
            };
        },
    }),
});
const mapListPage = ([files, nextQuery, apiResponse]: GetFilesResponse, digestMetadataKey?: string): readonly [readonly ListEntry[], Option.Option<string>] => {
    const objects: readonly ListEntry[] = files.map((file: File) => ({ _tag: 'Object', info: fileInfo(file.name, file.metadata, digestMetadataKey) }));
    const rawPrefixes =
        typeof apiResponse === 'object' && apiResponse !== null && 'prefixes' in apiResponse && Array.isArray(apiResponse.prefixes)
            ? apiResponse.prefixes.filter((value): value is string => typeof value === 'string')
            : [];
    const prefixes: readonly ListEntry[] = rawPrefixes.map((prefix) => ({ _tag: 'Prefix', prefix }));
    const nextToken = typeof nextQuery.pageToken === 'string' ? Option.some(nextQuery.pageToken) : Option.none<string>();
    return [[...objects, ...prefixes], nextToken];
};
const makeBackend = (config: GcsConfig): Effect.Effect<Backend> =>
    Effect.sync(() => {
        const storage = config.storage ?? new Storage(config.options);
        const bucket = storage.bucket(config.bucket);
        const head: Backend['head'] = (key) =>
            Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: gcsError('head', key) }).pipe(
                Effect.map(([metadata]) => Option.some(fileInfo(key, metadata, config.digestMetadataKey))),
                Effect.catchIf(({ reason }) => reason._tag === 'NotFound', Function.constant(Effect.succeedNone)),
            );
        const backend: Backend = {
            objects: gcsStore({ storage: gcsAdapter(storage), bucket: config.bucket, reservedPrefix: '', ...(config.digestMetadataKey === undefined ? {} : { digestMetadataKey: config.digestMetadataKey }) }),
            head,
            get: (key, options = {}) =>
                Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: gcsError('get', key) }).pipe(
                    Effect.flatMap(([metadata]) => {
                        const info = fileInfo(key, metadata, config.digestMetadataKey);
                        if (options.ifMatch !== undefined && info.etag !== options.ifMatch) {
                            return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                        }
                        const stream = Stream.fromAsyncIterable<Uint8Array, StorageError>(
                            bucket.file(key).createReadStream({
                                decompress: false,
                                ...(options.range === undefined ? {} : { start: options.range.start, ...(options.range.end === undefined ? {} : { end: options.range.end }) }),
                            }),
                            gcsError('get', key),
                        );
                        return Effect.succeed(ObjectStorage.read(info, stream));
                    }),
                ),
            put: (key, body, options = {}) =>
                ObjectStorage.toBytes(body).pipe(
                    Effect.flatMap((bytes) =>
                        Effect.tryPromise({
                            try: () =>
                                bucket.file(key).save(bytes, {
                                    ...(options.ifNoneMatch === '*' ? { preconditionOpts: { ifGenerationMatch: 0 } } : {}),
                                    metadata: {
                                        ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                                        ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                                        ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                                    },
                                }),
                            catch: gcsError('put', key),
                        }),
                    ),
                    Effect.andThen(head(key)),
                    Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'put', key }))),
                ),
            delete: (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: gcsError('delete', key) }).pipe(Effect.asVoid),
            deleteMany: (keys) =>
                Effect.forEach(keys, (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: gcsError('delete', key) }), { concurrency: 16, discard: true }),
            copy: (sourceKey, destinationKey, options = {}) =>
                Effect.tryPromise({
                    try: () =>
                        bucket.file(sourceKey).copy(bucket.file(destinationKey), {
                            ...(options.ifNoneMatch === '*' ? { preconditionOpts: { ifGenerationMatch: 0 } } : {}),
                            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                            ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        }),
                    catch: gcsError('copy', destinationKey),
                }).pipe(Effect.map(([copied]) => fileInfo(destinationKey, copied.metadata, config.digestMetadataKey))),
            list: (options = {}) => {
                const entries = Stream.paginate<string | undefined, ListEntry, StorageError>(undefined, (pageToken) =>
                    Effect.tryPromise({
                        try: () =>
                            bucket.getFiles({
                                autoPaginate: false,
                                ...(options.prefix === undefined ? {} : { prefix: options.prefix }),
                                ...(options.delimiter === undefined ? {} : { delimiter: options.delimiter }),
                                ...(options.limit === undefined ? {} : { maxResults: options.limit }),
                                ...(pageToken === undefined ? {} : { pageToken }),
                            }),
                        catch: gcsError('list', options.prefix),
                    }).pipe(Effect.map((response) => mapListPage(response, config.digestMetadataKey))),
                );
                return options.limit === undefined ? entries : Stream.take(entries, options.limit);
            },
            sign: Effect.fnUntraced(function* (target, options = {}) {
                if (target._tag !== 'GetObject' && target._tag !== 'PutObject') {
                    return yield* StorageError.of({ reason: { _tag: 'Unsupported', detail: `GCS V4 signing does not support ${target._tag}` }, operation: 'sign', key: target.key });
                }
                const now = yield* DateTime.now;
                const expires = DateTime.addDuration(now, options.expiresIn === undefined ? DEFAULT_EXPIRY : Duration.fromInputUnsafe(options.expiresIn)).pipe(DateTime.toDateUtc);
                const action = target._tag === 'GetObject' ? 'read' : 'write';
                const headers: Record<string, string> = target._tag === 'PutObject' && options.contentType !== undefined ? { 'Content-Type': options.contentType } : {};
                const [url] = yield* Effect.tryPromise({
                    try: () =>
                        bucket.file(target.key).getSignedUrl({
                            version: 'v4',
                            action,
                            expires,
                            ...(target._tag === 'PutObject' && options.contentType !== undefined ? { contentType: options.contentType } : {}),
                        }),
                    catch: gcsError('sign', target.key),
                });
                return ObjectStorage.Signed.make({ url, headers });
            }),
        };
        return backend;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gcs = {
    layer: (config: GcsConfig) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<GcsConfig>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gcs };
