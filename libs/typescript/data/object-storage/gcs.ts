import { GaxiosError, type PreconditionOptions, Storage, type StorageOptions } from '@google-cloud/storage';
import { ByteSize, Config, DateTime, Duration, Effect, Match, Option, Predicate, Record, Schema, Stream } from 'effect';
import { parseRetryAfterSeconds } from 'partial-content';
import { gcsStore } from 'partial-content/gcs';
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
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXPIRY = { default: Duration.minutes(15), min: Duration.seconds(1), max: Duration.days(7) } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ObjectMetadata = Schema.Struct({
    size: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
    contentType: Schema.optionalKey(Schema.String),
    etag: Schema.optionalKey(Schema.String),
    updated: Schema.optionalKey(Schema.String),
    contentEncoding: Schema.optionalKey(Schema.String),
    metadata: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.Null]))),
});
const CopyResource = Schema.Union([Schema.Struct({ resource: ObjectMetadata }), Schema.Struct({ data: Schema.Struct({ resource: ObjectMetadata }) })]);
const ListPrefixes = Schema.Union([Schema.Struct({ prefixes: Schema.Array(Schema.String) }), Schema.Struct({ data: Schema.Struct({ prefixes: Schema.Array(Schema.String) }) })]);
const NextPageToken = Schema.Struct({ pageToken: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const gcsError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const gaxiosCode = cause instanceof GaxiosError ? (cause.status ?? cause.response?.status ?? cause.code) : undefined;
        const raw = gaxiosCode ?? (Error.isError(cause) && 'code' in cause ? cause.code : undefined);
        const code = typeof raw === 'number' || typeof raw === 'string' ? Number(raw) : undefined;
        const reason: typeof StorageError.Reason.Type = Match.value(code).pipe(
            Match.when(404, () => ({ _tag: 'NotFound' as const })),
            Match.when(412, () => ({ _tag: 'PreconditionFailed' as const })),
            Match.whenOr(401, 403, () => ({ _tag: 'AccessDenied' as const })),
            Match.whenOr(429, 503, () => ({
                _tag: 'Throttled' as const,
                retryAfter: Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(cause instanceof GaxiosError ? cause.response?.headers.get('retry-after') : undefined, { allowHttpDate: true })), Duration.seconds),
            })),
            Match.orElse(() => ({ _tag: 'Unavailable' as const })),
        );
        return StorageError.of({ reason, operation, ...(key === undefined ? {} : { key }), cause });
    };
const fileInfo = (key: string, metadata: typeof ObjectMetadata.Type, digestMetadataKey?: string) => {
    const custom = metadata.metadata === undefined ? undefined : Record.filter(metadata.metadata, Predicate.isString);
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
const makeBackend = Effect.fnUntraced(function* (config: GcsConfig) {
    const storage = config.storage ?? (yield* Effect.sync(() => new Storage(config.options)));
    const bucket = storage.bucket(config.bucket);
    const head: Backend['head'] = (key) =>
        Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: gcsError('head', key) }).pipe(
            Effect.map(([metadata]) => Option.some(fileInfo(key, metadata, config.digestMetadataKey))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
    const deleteOne: Backend['delete'] = (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: gcsError('delete', key) }).pipe(Effect.asVoid);
    const backend: Backend = {
        objects: gcsStore({
            storage: {
                bucket: (name) => {
                    const target = storage.bucket(name);
                    return {
                        file: (key, opts) => {
                            const file = target.file(key, opts);
                            return {
                                getMetadata: () =>
                                    file.getMetadata().then(([meta]) => {
                                        const custom = meta.metadata === undefined ? undefined : Record.filter(meta.metadata, Predicate.isString);
                                        return [
                                            {
                                                size: meta.size === undefined ? '' : String(meta.size),
                                                ...(meta.etag === undefined ? {} : { etag: meta.etag }),
                                                ...(meta.generation === undefined ? {} : { generation: meta.generation }),
                                                ...(meta.updated === undefined ? {} : { updated: meta.updated }),
                                                ...(meta.contentEncoding === undefined ? {} : { contentEncoding: meta.contentEncoding }),
                                                ...(custom === undefined ? {} : { metadata: custom }),
                                            },
                                        ];
                                    }),
                                createReadStream: (readOpts) => file.createReadStream(readOpts),
                                getSignedUrl: (cfg) => file.getSignedUrl(cfg),
                            };
                        },
                    };
                },
            },
            bucket: config.bucket,
            reservedPrefix: '',
            ...(config.digestMetadataKey === undefined ? {} : { digestMetadataKey: config.digestMetadataKey }),
        }),
        head,
        get: Effect.fnUntraced(function* (key, options = {}) {
            const [metadata] = yield* Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: gcsError('get', key) });
            const info = fileInfo(key, metadata, config.digestMetadataKey);
            if (options.ifMatch !== undefined && options.ifMatch !== '*' && info.etag !== options.ifMatch) {
                return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
            }
            const pinned = metadata.generation === undefined ? bucket.file(key) : bucket.file(key, { generation: metadata.generation });
            const range = options.range === undefined ? {} : { start: options.range.start, ...(options.range.end === undefined ? {} : { end: options.range.end }) };
            const onStreamError = (cause: unknown): StorageError => {
                const error = gcsError('get', key)(cause);
                return options.ifMatch !== undefined && metadata.generation !== undefined && error.reason._tag === 'NotFound' ? StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key, cause }) : error;
            };
            return ObjectStorage.read(info, Stream.fromAsyncIterable<Uint8Array, StorageError>(pinned.createReadStream({ decompress: false, ...range }), onStreamError));
        }),
        put: Effect.fnUntraced(function* (key, body, options = {}) {
            if (options.ifMatch !== undefined && options.ifNoneMatch === '*') {
                return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
            }
            const current =
                options.ifMatch === undefined ? undefined : (yield* Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: gcsError('put', key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }))))[0];
            if (options.ifMatch !== undefined && ((options.ifMatch !== '*' && current?.etag !== options.ifMatch) || current?.generation === undefined)) {
                return yield* StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key });
            }
            const preconditionOpts: PreconditionOptions | undefined = Match.value({
                generation: current?.generation,
                metageneration: current?.metageneration,
                ifNoneMatch: options.ifNoneMatch,
            }).pipe(
                Match.when({ generation: Match.defined }, ({ generation, metageneration }) => ({
                    ifGenerationMatch: generation,
                    ...(metageneration === undefined ? {} : { ifMetagenerationMatch: metageneration }),
                })),
                Match.when({ ifNoneMatch: '*' }, () => ({ ifGenerationMatch: 0 })),
                Match.orElse(() => undefined),
            );
            const bytes = yield* ObjectStorage.toBytes(body);
            const file = bucket.file(key);
            yield* Effect.tryPromise({
                try: () =>
                    file.save(bytes, {
                        ...(preconditionOpts === undefined ? {} : { preconditionOpts }),
                        metadata: {
                            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                            ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                            ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        },
                    }),
                catch: gcsError('put', key),
            });
            if (file.metadata.etag !== undefined || file.metadata.size !== undefined) {
                return fileInfo(key, file.metadata, config.digestMetadataKey);
            }
            return yield* Option.match(yield* head(key), {
                onSome: Effect.succeed,
                onNone: () => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'put', key }),
            });
        }),
        delete: deleteOne,
        deleteMany: (keys) => Effect.forEach(keys, deleteOne, { concurrency: 16, discard: true }),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
            const [copied, apiResponse] = yield* Effect.tryPromise({
                try: () =>
                    bucket.file(sourceKey).copy(bucket.file(destinationKey), {
                        ...(options.ifNoneMatch === '*' ? { preconditionOpts: { ifGenerationMatch: 0 } } : {}),
                        ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                    }),
                catch: gcsError('copy', destinationKey),
            });
            const metadata = Schema.decodeUnknownOption(CopyResource)(apiResponse).pipe(
                Option.map((body) => ('data' in body ? body.data.resource : body.resource)),
                Option.filter((resource) => resource.etag !== undefined || resource.size !== undefined),
                Option.orElse(() => (copied.metadata.etag !== undefined || copied.metadata.size !== undefined ? Option.some(copied.metadata) : Option.none())),
            );
            return yield* Option.match(metadata, {
                onSome: (found) => Effect.succeed(fileInfo(destinationKey, found, config.digestMetadataKey)),
                onNone: () =>
                    Effect.map(
                        head(destinationKey),
                        Option.getOrElse(() => fileInfo(destinationKey, copied.metadata, config.digestMetadataKey)),
                    ),
            });
        }),
        list: (options = {}) => {
            if (options.limit !== undefined && options.limit <= 0) {
                return Stream.empty;
            }
            const entries = Stream.paginate<string | undefined, ListEntry, StorageError>(
                undefined,
                Effect.fnUntraced(function* (pageToken) {
                    const [files, nextQuery, apiResponse] = yield* Effect.tryPromise({
                        try: () =>
                            bucket.getFiles({
                                autoPaginate: false,
                                ...(options.prefix === undefined ? {} : { prefix: options.prefix }),
                                ...(options.delimiter === undefined ? {} : { delimiter: options.delimiter }),
                                ...(options.limit === undefined ? {} : { maxResults: options.limit }),
                                ...(pageToken === undefined ? {} : { pageToken }),
                            }),
                        catch: gcsError('list', options.prefix),
                    });
                    const objects: readonly ListEntry[] = files.map((file) => ({ _tag: 'Object', info: fileInfo(file.name, file.metadata, config.digestMetadataKey) }));
                    const prefixes: readonly ListEntry[] = Option.match(Schema.decodeUnknownOption(ListPrefixes)(apiResponse), {
                        onNone: () => [],
                        onSome: (body) => ('data' in body ? body.data.prefixes : body.prefixes).map((prefix) => ({ _tag: 'Prefix', prefix })),
                    });
                    const next = Option.map(Schema.decodeUnknownOption(NextPageToken)(nextQuery), ({ pageToken: token }) => token);
                    return [[...objects, ...prefixes], next] as const;
                }),
            );
            return options.limit === undefined ? entries : Stream.take(entries, options.limit);
        },
        sign: Effect.fnUntraced(function* (target, options = {}) {
            if (target._tag !== 'GetObject' && target._tag !== 'PutObject') {
                return yield* StorageError.of({ reason: { _tag: 'Unsupported', detail: `GCS V4 signing does not support ${target._tag}` }, operation: 'sign', key: target.key });
            }
            const duration = options.expiresIn === undefined ? EXPIRY.default : Duration.fromInputUnsafe(options.expiresIn);
            if (!Duration.isFinite(duration) || Duration.isGreaterThan(duration, EXPIRY.max)) {
                return yield* StorageError.of({ reason: { _tag: 'Unsupported', detail: `GCS V4 signed URL expiry exceeds ${Duration.format(EXPIRY.max)}` }, operation: 'sign', key: target.key });
            }
            const now = yield* DateTime.now;
            const accessibleAt = DateTime.toDateUtc(now);
            const expires = DateTime.toDateUtc(DateTime.addDuration(now, Duration.max(duration, EXPIRY.min)));
            const isPut = target._tag === 'PutObject';
            const contentType = isPut ? options.contentType : undefined;
            const size = isPut ? options.size : undefined;
            const headers: Record<string, string> = {
                ...(isPut ? { 'x-goog-if-generation-match': '0' } : {}),
                ...(contentType === undefined ? {} : { 'Content-Type': contentType }),
            };
            const extensionHeaders: Record<string, string> = {
                'x-goog-if-generation-match': '0',
                ...(size === undefined ? {} : { 'content-length': `${ByteSize.toNumberUnsafe(size)}` }),
            };
            const [url] = yield* Effect.tryPromise({
                try: () =>
                    bucket.file(target.key).getSignedUrl({
                        version: 'v4',
                        action: isPut ? 'write' : 'read',
                        accessibleAt,
                        expires,
                        ...(contentType === undefined ? {} : { contentType }),
                        ...(isPut ? { extensionHeaders } : {}),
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
