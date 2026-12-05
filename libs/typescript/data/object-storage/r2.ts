import { Array, ByteSize, Config, DateTime, Effect, Option, Stream } from 'effect';
import { r2Store } from 'partial-content/r2';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type AwsSigningConfig = Effect.Success<typeof ObjectStorage.awsEnvConfig>;
interface R2Config {
    readonly bucket: R2Bucket;
    readonly name: string;
    readonly signing?: AwsSigningConfig;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DELETE_BATCH_LIMIT = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const r2Error =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError =>
        StorageError.of({ reason: { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
const digestOf = (checksum: ArrayBuffer | undefined): string | undefined => (checksum === undefined ? undefined : new Uint8Array(checksum).toBase64());
const r2Info = (object: R2Object): ObjectInfo => {
    const digest = digestOf(object.checksums.sha256);
    return {
        key: object.key,
        size: ByteSize.bytes(object.size),
        ...(object.httpMetadata?.contentType === undefined ? {} : { contentType: object.httpMetadata.contentType }),
        etag: object.httpEtag,
        lastModified: DateTime.fromDateUnsafe(object.uploaded),
        ...(object.httpMetadata?.contentEncoding === undefined ? {} : { contentEncoding: object.httpMetadata.contentEncoding }),
        ...(digest === undefined ? {} : { digest }),
        ...(object.customMetadata === undefined ? {} : { metadata: object.customMetadata }),
    };
};
const hasBody = (object: R2Object): object is R2ObjectBody => 'body' in object;
const makeBackend = (config: R2Config): Effect.Effect<Backend> => {
    const { bucket, name, signing } = config;
    const head: Backend['head'] = (key) => Effect.tryPromise({ try: () => bucket.head(key), catch: r2Error('head', key) }).pipe(Effect.map((found) => Option.map(Option.fromNullOr(found), r2Info)));
    const get: Backend['get'] = (key, options = {}) =>
        Effect.tryPromise({
            try: () =>
                bucket.get(key, {
                    ...(options.range === undefined ? {} : { range: options.range.end === undefined ? { offset: options.range.start } : { offset: options.range.start, length: options.range.end - options.range.start + 1 } }),
                    ...(options.ifMatch === undefined ? {} : { onlyIf: { etagMatches: options.ifMatch } }),
                }),
            catch: r2Error('get', key),
        }).pipe(
            Effect.flatMap((result) => {
                if (result === null) {
                    return StorageError.of({ reason: { _tag: 'NotFound' }, operation: 'get', key });
                }
                if (!hasBody(result)) {
                    return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'get', key });
                }
                const stream = Stream.fromReadableStream<Uint8Array, StorageError>({
                    evaluate: () => result.body,
                    onError: r2Error('get', key),
                });
                return Effect.succeed(ObjectStorage.read(r2Info(result), stream));
            }),
        );
    const put: Backend['put'] = (key, body, options = {}) =>
        ObjectStorage.toBytes(body).pipe(
            Effect.flatMap((bytes) => {
                const httpMetadata: R2HTTPMetadata = {
                    ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                    ...(options.contentEncoding === undefined ? {} : { contentEncoding: options.contentEncoding }),
                    ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                };
                const onlyIf: R2Conditional | undefined =
                    options.ifNoneMatch === undefined && options.ifMatch === undefined
                        ? undefined
                        : {
                              ...(options.ifNoneMatch === undefined ? {} : { etagDoesNotMatch: options.ifNoneMatch }),
                              ...(options.ifMatch === undefined ? {} : { etagMatches: options.ifMatch }),
                          };
                const putOptions: R2PutOptions = {
                    ...(Object.keys(httpMetadata).length === 0 ? {} : { httpMetadata }),
                    ...(options.metadata === undefined ? {} : { customMetadata: { ...options.metadata } }),
                };
                return Effect.tryPromise<R2Object | null, StorageError>({
                    try: () => (onlyIf === undefined ? bucket.put(key, bytes, putOptions) : bucket.put(key, bytes, { ...putOptions, onlyIf })),
                    catch: r2Error('put', key),
                });
            }),
            Effect.flatMap((stored) => (stored === null ? StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }) : Effect.succeed(r2Info(stored)))),
        );
    const backend: Backend = {
        objects: r2Store({ bucket, reservedPrefix: '' }),
        ...(signing === undefined ? {} : ObjectStorage.sigV4(name, signing)),
        head,
        get,
        put,
        delete: (key) => Effect.tryPromise({ try: () => bucket.delete(key), catch: r2Error('delete', key) }),
        deleteMany: (keys) =>
            Effect.forEach(
                Array.chunksOf(keys, DELETE_BATCH_LIMIT),
                (chunk) => Effect.tryPromise({ try: () => bucket.delete([...chunk]), catch: r2Error('delete') }),
                { discard: true },
            ),
        copy: (sourceKey, destinationKey, options = {}) =>
            get(sourceKey).pipe(
                Effect.flatMap((source) => {
                    const contentType = options.contentType ?? source.info.contentType;
                    const metadata = options.metadata ?? source.info.metadata;
                    return put(destinationKey, source.stream, {
                        ...(contentType === undefined ? {} : { contentType }),
                        ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }),
                        ...(metadata === undefined ? {} : { metadata }),
                    });
                }),
            ),
        list: (options = {}) => {
            const entries = Stream.paginate<string | undefined, ListEntry, StorageError>(undefined, (cursor) =>
                Effect.tryPromise({
                    try: () =>
                        bucket.list({
                            ...(options.prefix === undefined ? {} : { prefix: options.prefix }),
                            ...(options.delimiter === undefined ? {} : { delimiter: options.delimiter }),
                            ...(options.limit === undefined ? {} : { limit: options.limit }),
                            ...(cursor === undefined ? {} : { cursor }),
                        }),
                    catch: r2Error('list', options.prefix),
                }).pipe(
                    Effect.map((page) => {
                        const objects: readonly ListEntry[] = page.objects.map((object) => ({ _tag: 'Object', info: r2Info(object) }));
                        const prefixes: readonly ListEntry[] = page.delimitedPrefixes.map((prefix) => ({ _tag: 'Prefix', prefix }));
                        const next = page.truncated ? Option.some(page.cursor) : Option.none<string>();
                        return [[...objects, ...prefixes], next] as const;
                    }),
                ),
            );
            return options.limit === undefined ? entries : Stream.take(entries, options.limit);
        },
        abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: r2Error('abort', key) }),
    };
    return Effect.succeed(backend);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = {
    layer: (config: R2Config) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<R2Config>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
