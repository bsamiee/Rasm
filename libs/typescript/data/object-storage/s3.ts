import { AbortMultipartUploadCommand, CopyObjectCommand, DeleteObjectCommand, DeleteObjectsCommand, GetObjectCommand, HeadObjectCommand, NoSuchKey, NoSuchUpload, NotFound, paginateListObjectsV2, PutObjectCommand, S3Client, S3ServiceException } from '@aws-sdk/client-s3';
import { Array, ByteSize, Config, DateTime, Duration, Effect, Function, Option, Redacted, type Scope, Stream } from 'effect';
import { parseRetryAfterSeconds } from 'partial-content';
import { s3Store } from 'partial-content/s3';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface S3Config {
    readonly bucket: string;
    readonly endpoint: string;
    readonly publicEndpoint?: Option.Option<string>;
    readonly region: string;
    readonly accessKeyId: Redacted.Redacted<string>;
    readonly secretAccessKey: Redacted.Redacted<string>;
    readonly sessionToken?: Option.Option<Redacted.Redacted<string>>;
    readonly forcePathStyle?: boolean;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DELETE_BATCH_LIMIT = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const s3Reason = (cause: unknown): typeof StorageError.Reason.Type => {
    const status = cause instanceof S3ServiceException ? cause.$metadata.httpStatusCode : undefined;
    const name = Error.isError(cause) ? cause.name : undefined;
    if (cause instanceof NotFound || cause instanceof NoSuchKey || status === 404 || name === 'NotFound' || name === 'NoSuchKey') {
        return { _tag: 'NotFound' };
    }
    if (status === 412 || name === 'PreconditionFailed') {
        return { _tag: 'PreconditionFailed' };
    }
    if (status === 401 || status === 403 || name === 'AccessDenied') {
        return { _tag: 'AccessDenied' };
    }
    if (status === 429 || status === 503 || name === 'SlowDown' || name === 'TooManyRequests') {
        const rawRetry = cause instanceof S3ServiceException ? cause.$response?.headers['retry-after'] : undefined;
        return { _tag: 'Throttled', retryAfter: Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(rawRetry, { allowHttpDate: true })), Duration.seconds) };
    }
    return { _tag: 'Unavailable' };
};
const s3Error =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError =>
        StorageError.of({ reason: s3Reason(cause), operation, ...(key === undefined ? {} : { key }), cause });
const run = <A>(operation: typeof StorageError.Operation.Type, send: (abortSignal: AbortSignal) => Promise<A>, key?: string) => Effect.tryPromise({ try: send, catch: s3Error(operation, key) });
const makeInfo = (
    key: string,
    data: {
        readonly size?: number | undefined;
        readonly contentType?: string | undefined;
        readonly etag?: string | undefined;
        readonly lastModified?: Date | undefined;
        readonly contentEncoding?: string | undefined;
        readonly digest?: string | undefined;
        readonly metadata?: Readonly<Record<string, string>> | undefined;
    },
): ObjectInfo => ({
    key,
    size: ByteSize.bytes(data.size ?? 0),
    ...(data.contentType === undefined ? {} : { contentType: data.contentType }),
    ...(data.etag === undefined ? {} : { etag: data.etag }),
    ...(data.lastModified === undefined ? {} : { lastModified: DateTime.fromDateUnsafe(data.lastModified) }),
    ...(data.contentEncoding === undefined ? {} : { contentEncoding: data.contentEncoding }),
    ...(data.digest === undefined ? {} : { digest: data.digest }),
    ...(data.metadata === undefined ? {} : { metadata: data.metadata }),
});
const makeBackend: (config: S3Config) => Effect.Effect<Backend, never, Scope.Scope> = Effect.fnUntraced(function* (config: S3Config) {
    const { bucket, endpoint, region, accessKeyId, secretAccessKey, forcePathStyle = true } = config;
    const sessionToken = config.sessionToken ?? Option.none();
    const publicEndpoint = config.publicEndpoint ?? Option.none();
    const client = yield* Effect.acquireRelease(
        Effect.sync(
            () =>
                new S3Client({
                    forcePathStyle,
                    requestChecksumCalculation: 'WHEN_REQUIRED',
                    endpoint,
                    region,
                    credentials: {
                        accessKeyId: Redacted.value(accessKeyId),
                        secretAccessKey: Redacted.value(secretAccessKey),
                        ...(Option.isSome(sessionToken) ? { sessionToken: Redacted.value(sessionToken.value) } : {}),
                    },
                }),
        ),
        (opened) => Effect.sync(() => opened.destroy()),
    );
    const head = (key: string): Effect.Effect<Option.Option<ObjectInfo>, StorageError> =>
        run('head', (abortSignal) => client.send(new HeadObjectCommand({ Bucket: bucket, Key: key }), { abortSignal }), key).pipe(
            Effect.map((result) => Option.some(makeInfo(key, { size: result.ContentLength, contentType: result.ContentType, etag: result.ETag, lastModified: result.LastModified, contentEncoding: result.ContentEncoding, digest: result.ChecksumSHA256, metadata: result.Metadata }))),
            Effect.catchIf(({ reason }) => reason._tag === 'NotFound', Function.constant(Effect.succeedNone)),
        );
    const signing = ObjectStorage.sigV4(bucket, { endpoint, publicEndpoint, region, accessKeyId, secretAccessKey, sessionToken });
    const backend: Backend = {
        objects: s3Store({ client, bucket, reservedPrefix: '' }),
        ...signing,
        head,
        get: (key, options = {}) =>
            run(
                'get',
                (abortSignal) =>
                    client.send(
                        new GetObjectCommand({
                            Bucket: bucket,
                            Key: key,
                            ...(options.range === undefined ? {} : { Range: options.range.end === undefined ? `bytes=${options.range.start}-` : `bytes=${options.range.start}-${options.range.end}` }),
                            ...(options.ifMatch === undefined ? {} : { IfMatch: options.ifMatch }),
                        }),
                        { abortSignal },
                    ),
                key,
            ).pipe(
                Effect.map((result) => {
                    const info = makeInfo(key, { size: result.ContentLength, contentType: result.ContentType, etag: result.ETag, lastModified: result.LastModified, contentEncoding: result.ContentEncoding, digest: result.ChecksumSHA256, metadata: result.Metadata });
                    const { Body } = result;
                    if (Body === undefined) {
                        return ObjectStorage.read(info, Stream.empty);
                    }
                    const stream = Stream.fromReadableStream<Uint8Array, StorageError>({
                        evaluate: () => Body.transformToWebStream(),
                        onError: s3Error('get', key),
                    });
                    return ObjectStorage.read(info, stream);
                }),
            ),
        put: (key, body, options = {}) =>
            ObjectStorage.toBytes(body).pipe(
                Effect.flatMap((bytes) =>
                    run(
                        'put',
                        (abortSignal) =>
                            client.send(
                                new PutObjectCommand({
                                    Bucket: bucket,
                                    Key: key,
                                    Body: bytes,
                                    ...(options.contentType === undefined ? {} : { ContentType: options.contentType }),
                                    ...(options.contentEncoding === undefined ? {} : { ContentEncoding: options.contentEncoding }),
                                    ...(options.cacheControl === undefined ? {} : { CacheControl: options.cacheControl }),
                                    ...(options.ifNoneMatch === undefined ? {} : { IfNoneMatch: options.ifNoneMatch }),
                                    ...(options.ifMatch === undefined ? {} : { IfMatch: options.ifMatch }),
                                    ...(options.metadata === undefined ? {} : { Metadata: { ...options.metadata } }),
                                }),
                                { abortSignal },
                            ),
                        key,
                    ).pipe(Effect.map((result) => makeInfo(key, { size: bytes.byteLength, contentType: options.contentType, etag: result.ETag, contentEncoding: options.contentEncoding, digest: result.ChecksumSHA256, metadata: options.metadata }))),
                ),
            ),
        delete: (key) => run('delete', (abortSignal) => client.send(new DeleteObjectCommand({ Bucket: bucket, Key: key }), { abortSignal }), key).pipe(Effect.asVoid),
        deleteMany: (keys) =>
            Effect.forEach(
                Array.chunksOf(keys, DELETE_BATCH_LIMIT),
                (chunk) => {
                    const Objects = chunk.map((Key) => ({ Key }));
                    return run('delete', (abortSignal) => client.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects, Quiet: true } }), { abortSignal }));
                },
                { discard: true },
            ),
        copy: (sourceKey, destinationKey, options = {}) => {
            const copySource = [bucket, ...sourceKey.split('/')].map(encodeURIComponent).join('/');
            const replaceMetadata = options.contentType !== undefined || options.metadata !== undefined;
            return run(
                'copy',
                (abortSignal) =>
                    client.send(
                        new CopyObjectCommand({
                            Bucket: bucket,
                            Key: destinationKey,
                            CopySource: copySource,
                            ...(options.ifNoneMatch === undefined ? {} : { IfNoneMatch: options.ifNoneMatch }),
                            ...(replaceMetadata ? { MetadataDirective: 'REPLACE' as const } : {}),
                            ...(options.contentType === undefined ? {} : { ContentType: options.contentType }),
                            ...(options.metadata === undefined ? {} : { Metadata: { ...options.metadata } }),
                        }),
                        { abortSignal },
                    ),
                destinationKey,
            ).pipe(
                Effect.flatMap((result) =>
                    head(destinationKey).pipe(
                        Effect.map(Option.getOrElse(() => makeInfo(destinationKey, { etag: result.CopyObjectResult?.ETag, lastModified: result.CopyObjectResult?.LastModified, contentType: options.contentType }))),
                    ),
                ),
            );
        },
        list: (options = {}) => {
            const entries = Stream.fromAsyncIterable(
                paginateListObjectsV2(
                    { client, ...(options.limit === undefined ? {} : { pageSize: options.limit }) },
                    {
                        Bucket: bucket,
                        ...(options.prefix === undefined ? {} : { Prefix: options.prefix }),
                        ...(options.delimiter === undefined ? {} : { Delimiter: options.delimiter }),
                    },
                ),
                s3Error('list', options.prefix),
            ).pipe(
                Stream.flatMap((page) => {
                    const objects: readonly ListEntry[] = (page.Contents ?? []).flatMap((item) => (item.Key === undefined ? [] : [{ _tag: 'Object' as const, info: makeInfo(item.Key, { size: item.Size, etag: item.ETag, lastModified: item.LastModified }) }]));
                    const prefixes: readonly ListEntry[] = (page.CommonPrefixes ?? []).flatMap((item) => (item.Prefix === undefined ? [] : [{ _tag: 'Prefix' as const, prefix: item.Prefix }]));
                    return Stream.fromIterable([...objects, ...prefixes]);
                }),
            );
            return options.limit === undefined ? entries : Stream.take(entries, options.limit);
        },
        abortUpload: (key, UploadId) =>
            run('abort', (abortSignal) => client.send(new AbortMultipartUploadCommand({ Bucket: bucket, Key: key, UploadId }), { abortSignal }), key).pipe(
                Effect.asVoid,
                Effect.catchIf(({ reason, cause }) => reason._tag === 'NotFound' || cause instanceof NoSuchUpload, Function.constant(Effect.void)),
            ),
    };
    return backend;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const S3 = {
    layer: (config: S3Config) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<S3Config>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
    env: (bucket: string) => ObjectStorage.layer(ObjectStorage.awsEnvConfig.pipe(Effect.flatMap((signing) => makeBackend({ bucket, ...signing })))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { S3 };
