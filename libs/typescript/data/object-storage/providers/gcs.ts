import { GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
import { ByteSize, Config, DateTime, Effect, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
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

// --- [MODELS] --------------------------------------------------------------------------

class ObjectMetadata extends Schema.Opaque<ObjectMetadata>()(
    Schema.Struct({
        size: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
        contentType: Schema.optionalKey(Schema.String),
        etag: Schema.optionalKey(Schema.String),
        updated: Schema.optionalKey(Schema.String),
        contentEncoding: Schema.optionalKey(Schema.String),
        metadata: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.Null]))),
    }),
) {}
const CopyResource = Schema.Union([Schema.Struct({ resource: ObjectMetadata }), Schema.Struct({ data: Schema.Struct({ resource: ObjectMetadata }) })]);
const ListPrefixes = Schema.Union([Schema.Struct({ prefixes: Schema.Array(Schema.String) }), Schema.Struct({ data: Schema.Struct({ prefixes: Schema.Array(Schema.String) }) })]);
const NextPageToken = Schema.Struct({ pageToken: Schema.NonEmptyString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = StorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));
const fileInfo = (key: string, metadata: ObjectMetadata, digestMetadataKey?: string) => {
    const custom = UndefinedOr.map(metadata.metadata, Record.filter(Predicate.isString));
    return {
        key,
        size: ByteSize.bytes(Number(metadata.size ?? 0)),
        contentType: metadata.contentType,
        etag: metadata.etag,
        lastModified: Option.fromUndefinedOr(metadata.updated).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
        contentEncoding: metadata.contentEncoding,
        digest: UndefinedOr.map(digestMetadataKey, (name) => custom?.[name]),
        metadata: custom,
    };
};
const makeBackend = Effect.fnUntraced(function* (config: GcsConfig) {
    const storage = config.storage ?? (yield* Effect.sync(() => new Storage(config.options)));
    const bucket = storage.bucket(config.bucket);
    const head: Backend['head'] = (key) =>
        Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('head', key) }).pipe(
            Effect.map(([metadata]) => Option.some(fileInfo(key, metadata, config.digestMetadataKey))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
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
        get: Effect.fnUntraced(function* (key, options) {
            const [metadata] = yield* Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('get', key) });
            const { info, range } = yield* ObjectStorage.resolveRead(key, fileInfo(key, metadata, config.digestMetadataKey), options);
            const pinned = bucket.file(key, metadata.generation === undefined ? {} : { generation: metadata.generation });
            return {
                info,
                stream: Stream.fromAsyncIterable<Uint8Array, StorageError>(pinned.createReadStream({ decompress: false, ...Option.getOrUndefined(range) }), (cause) => {
                    const error = fail('get', key)(cause);
                    return options.ifMatch !== undefined && metadata.generation !== undefined && error.reason._tag === 'NotFound' ? StorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(cause) : error;
                }),
            };
        }),
        put: Effect.fnUntraced(function* (key, bytes, options) {
            const file = bucket.file(key);
            const [current] = options.ifMatch === undefined ? [] : yield* Effect.tryPromise({ try: () => file.getMetadata(), catch: fail('put', key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)()));
            yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(), Effect.succeed(options.ifMatch !== undefined && (current?.generation === undefined || (options.ifMatch !== '*' && current.etag !== options.ifMatch))));
            yield* Effect.tryPromise({
                try: () =>
                    file.save(bytes, {
                        preconditionOpts: Record.filter({ ifGenerationMatch: current?.generation ?? UndefinedOr.map(options.ifNoneMatch, () => 0), ifMetagenerationMatch: current?.metageneration }, Predicate.isNotUndefined),
                        metadata: {
                            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                            ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                            ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        },
                    }),
                catch: fail('put', key),
            });
            return file.metadata.etag !== undefined || file.metadata.size !== undefined ? fileInfo(key, file.metadata, config.digestMetadataKey) : yield* head(key).pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'Unavailable' }, 'put', key))));
        }),
        delete: (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: fail('delete', key) }).pipe(Effect.asVoid),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
            const [copied, apiResponse] = yield* Effect.tryPromise({
                try: () =>
                    bucket.file(sourceKey).copy(bucket.file(destinationKey), {
                        ...(options.ifNoneMatch === '*' ? { preconditionOpts: { ifGenerationMatch: 0 } } : {}),
                        ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                    }),
                catch: fail('copy', destinationKey),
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
        list: ({ prefix, delimiter, limit }) =>
            Stream.paginate<string | undefined, ListEntry, StorageError>(
                undefined,
                Effect.fnUntraced(function* (pageToken) {
                    const [files, nextQuery, apiResponse] = yield* Effect.tryPromise({
                        try: () =>
                            bucket.getFiles({
                                autoPaginate: false,
                                ...(prefix === undefined ? {} : { prefix }),
                                ...(delimiter === undefined ? {} : { delimiter }),
                                maxResults: Math.min(limit, 1000),
                                ...(pageToken === undefined ? {} : { pageToken }),
                            }),
                        catch: fail('list', prefix),
                    });
                    const objects: readonly ListEntry[] = files.map((file) => ({ _tag: 'Object', info: fileInfo(file.name, file.metadata, config.digestMetadataKey) }));
                    const prefixes: readonly ListEntry[] = Option.match(Schema.decodeUnknownOption(ListPrefixes)(apiResponse), {
                        onNone: () => [],
                        onSome: (body) => ('data' in body ? body.data.prefixes : body.prefixes).map((entry) => ({ _tag: 'Prefix', prefix: entry })),
                    });
                    const next = Option.map(Schema.decodeUnknownOption(NextPageToken)(nextQuery), ({ pageToken: token }) => token);
                    return [[...objects, ...prefixes], next] as const;
                }),
            ),
        sign: Effect.fnUntraced(function* (target, options) {
            const contentType = options.contentType === undefined ? {} : { contentType: options.contentType };
            const request = yield* ObjectStorage.Request.matchOrElse(
                target,
                {
                    GetObject: () => Effect.succeed({ action: 'read' as const, headers: {}, config: {} }),
                    PutObject: () =>
                        Effect.succeed({
                            action: 'write' as const,
                            headers: { 'x-goog-if-generation-match': '0', ...Struct.renameKeys(contentType, { contentType: 'Content-Type' }) },
                            config: { ...contentType, extensionHeaders: { 'x-goog-if-generation-match': '0', ...(options.size === undefined ? {} : { 'content-length': `${ByteSize.toBigInt(options.size)}` }) } },
                        }),
                },
                () => StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
            );
            const [now, duration] = yield* Effect.all([DateTime.now, ObjectStorage.signExpiry(target.key, options.expiresIn)]);
            const [url] = yield* Effect.tryPromise({
                try: () => bucket.file(target.key).getSignedUrl({ version: 'v4', action: request.action, accessibleAt: DateTime.toDateUtc(now), expires: now.pipe(DateTime.addDuration(duration), DateTime.toDateUtc), ...request.config }),
                catch: fail('sign', target.key),
            });
            return ObjectStorage.Signed.make({ url, headers: request.headers });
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
