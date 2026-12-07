import { type FileMetadata, GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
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
type ListEntry = Stream.Success<ReturnType<Backend['list']>>;

// --- [MODELS] --------------------------------------------------------------------------

const CopyResponse = Schema.Struct({
    data: Schema.Struct({
        resource: Schema.Struct({
            size: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
            contentType: Schema.optionalKey(Schema.String),
            etag: Schema.optionalKey(Schema.String),
            updated: Schema.optionalKey(Schema.String),
            contentEncoding: Schema.optionalKey(Schema.String),
            metadata: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Finite, Schema.Boolean, Schema.Null]))),
        }),
    }),
});
const ListResponse = Schema.Struct({ data: Schema.Struct({ prefixes: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), nextPageToken: Schema.optionalKey(Schema.NonEmptyString) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = StorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));
const makeBackend = Effect.fnUntraced(function* (config: GcsConfig) {
    const storage = config.storage ?? (yield* Effect.sync(() => new Storage(config.options)));
    const bucket = storage.bucket(config.bucket);
    const fileInfo = (key: string, metadata: FileMetadata) => {
        const custom = UndefinedOr.map(metadata.metadata, Record.filter(Predicate.isString));
        return {
            key,
            size: ByteSize.bytes(Number(metadata.size ?? 0)),
            contentType: metadata.contentType,
            etag: metadata.etag,
            lastModified: Option.fromUndefinedOr(metadata.updated).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
            contentEncoding: metadata.contentEncoding,
            digest: UndefinedOr.map(config.digestMetadataKey, (name) => custom?.[name]),
            metadata: custom,
        };
    };
    const backend: Backend = {
        objects: gcsStore({
            storage: {
                bucket: () => ({
                    file: (key, opts) => {
                        const file = bucket.file(key, opts);
                        return {
                            getMetadata: () => file.getMetadata().then(([{ size = '', metadata = {}, ...fields }]) => [{ ...fields, size: String(size), metadata: Record.filter(metadata, Predicate.isString) }]),
                            createReadStream: (readOpts) => file.createReadStream(readOpts),
                            getSignedUrl: (signing) => file.getSignedUrl(signing),
                        };
                    },
                }),
            },
            bucket: config.bucket,
            reservedPrefix: '',
            ...Struct.pick(config, ['digestMetadataKey']),
        }),
        head: (key) =>
            Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('head', key) }).pipe(
                Effect.map(([metadata]) => Option.some(fileInfo(key, metadata))),
                Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
            ),
        get: Effect.fnUntraced(function* (key, options) {
            const [metadata] = yield* Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('get', key) });
            const { info, range } = yield* ObjectStorage.resolveRead(key, fileInfo(key, metadata), options);
            return {
                info,
                stream: Stream.fromAsyncIterable<Uint8Array, StorageError>(bucket.file(key, Struct.pick(metadata, ['generation'])).createReadStream({ decompress: false, ...Option.getOrUndefined(range) }), (cause) => {
                    const error = fail('get', key)(cause);
                    return options.ifMatch !== undefined && error.reason._tag === 'NotFound' ? StorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(cause) : error;
                }),
            };
        }),
        put: Effect.fnUntraced(function* (key, bytes, options) {
            const file = bucket.file(key);
            const current = yield* Effect.tryPromise({ try: () => file.getMetadata(), catch: fail('put', key) }).pipe(
                Effect.when(Effect.succeed(options.ifMatch !== undefined)),
                Effect.map(Option.map(([metadata]) => metadata)),
                Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
            );
            yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(), Effect.succeed(ObjectStorage.preconditionFails(current, options)));
            yield* Effect.tryPromise({
                try: () =>
                    file.save(bytes, {
                        preconditionOpts: Option.match(current, {
                            onNone: () => (options.ifNoneMatch === '*' ? { ifGenerationMatch: 0 } : {}),
                            onSome: (held) => Struct.renameKeys(Struct.pick(held, ['generation', 'metageneration']), { generation: 'ifGenerationMatch', metageneration: 'ifMetagenerationMatch' }),
                        }),
                        metadata: {
                            ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                            ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                            ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        },
                    }),
                catch: fail('put', key),
            });
            return fileInfo(key, file.metadata);
        }),
        delete: (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: fail('delete', key) }).pipe(Effect.asVoid),
        copy: (sourceKey, destinationKey, options) =>
            Effect.tryPromise({
                try: () =>
                    bucket.file(sourceKey).copy(bucket.file(destinationKey), {
                        ...(options.ifNoneMatch === '*' ? { preconditionOpts: { ifGenerationMatch: 0 } } : {}),
                        ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                    }),
                catch: fail('copy', destinationKey),
            }).pipe(
                Effect.flatMap(([, response]) => Schema.decodeUnknownEffect(CopyResponse)(response)),
                Effect.catchTag('SchemaError', fail('copy', destinationKey)),
                Effect.map(({ data }) => fileInfo(destinationKey, data.resource)),
            ),
        list: ({ prefix, delimiter, limit }) =>
            Stream.paginate<string | undefined, ListEntry, StorageError>(
                undefined,
                Effect.fnUntraced(function* (pageToken) {
                    const [files, , response] = yield* Effect.tryPromise({ try: () => bucket.getFiles({ autoPaginate: false, maxResults: Math.min(limit, 1000), ...Record.filter({ prefix, delimiter, pageToken }, Predicate.isString) }), catch: fail('list', prefix) });
                    const { data } = yield* Schema.decodeUnknownEffect(ListResponse)(response).pipe(Effect.catchTag('SchemaError', fail('list', prefix)));
                    return [[...files.map((file): ListEntry => ({ _tag: 'Object', info: fileInfo(file.name, file.metadata) })), ...data.prefixes.map((entry): ListEntry => ({ _tag: 'Prefix', prefix: entry }))], Option.fromUndefinedOr(data.nextPageToken)] as const;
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
