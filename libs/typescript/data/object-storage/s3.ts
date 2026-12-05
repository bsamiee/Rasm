import {
    type $Command,
    AbortMultipartUploadCommand,
    CopyObjectCommand,
    DeleteObjectCommand,
    DeleteObjectsCommand,
    GetObjectCommand,
    HeadObjectCommand,
    paginateListObjectsV2,
    PutObjectCommand,
    S3Client,
    type S3ClientResolvedConfig,
    S3ServiceException,
    type ServiceInputTypes,
    type ServiceOutputTypes,
} from '@aws-sdk/client-s3';
import { Array, ByteSize, Config, DateTime, Duration, Effect, Option, Redacted, type Scope, Stream } from 'effect';
import { isSha256Base64, parseRetryAfterSeconds } from 'partial-content';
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const S3_BATCH_LIMIT = 1000;
const ACCESS_DENIED_CODES: ReadonlySet<string> = new Set(['AccessDenied', 'AccountProblem', 'AllAccessDisabled', 'ExpiredToken', 'InvalidAccessKeyId', 'SignatureDoesNotMatch']);
const THROTTLED_CODES: ReadonlySet<string> = new Set(['ProvisionedThroughputExceededException', 'RequestThrottled', 'RequestThrottledException', 'SlowDown', 'ThrottlingException', 'TooManyRequests', 'TooManyRequestsException']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const s3Reason = ({ name, status, throttling = false, headers }: { readonly name?: string | undefined; readonly status?: number | undefined; readonly throttling?: boolean | undefined; readonly headers?: Readonly<Record<string, string>> | undefined }): typeof StorageError.Reason.Type => {
    if (name === 'NoSuchBucket') {
        return { _tag: 'Unavailable' };
    }
    if (name === 'KeyTooLongError') {
        return { _tag: 'InvalidKey' };
    }
    if (status === 404 || name === 'NotFound' || name === 'NoSuchKey' || name === 'NoSuchUpload') {
        return { _tag: 'NotFound' };
    }
    if (status === 412 || name === 'PreconditionFailed' || name === 'ConditionalRequestConflict') {
        return { _tag: 'PreconditionFailed' };
    }
    if (status === 401 || status === 403 || (name !== undefined && ACCESS_DENIED_CODES.has(name))) {
        return { _tag: 'AccessDenied' };
    }
    if (status === 429 || status === 503 || throttling || (name !== undefined && THROTTLED_CODES.has(name))) {
        const rawRetry = headers === undefined ? undefined : Object.entries(headers).find(([header]) => header.toLowerCase() === 'retry-after')?.[1];
        return { _tag: 'Throttled', retryAfter: Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(rawRetry, { allowHttpDate: true })), Duration.seconds) };
    }
    return { _tag: 'Unavailable' };
};
const s3Error =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const s3 = cause instanceof S3ServiceException ? cause : undefined;
        return StorageError.of({
            reason: s3Reason({
                name: Error.isError(cause) ? cause.name : undefined,
                status: s3?.$metadata.httpStatusCode,
                throttling: s3?.$retryable?.throttling,
                headers: s3?.$response?.headers,
            }),
            operation,
            ...(key === undefined ? {} : { key }),
            cause,
        });
    };
const objectInfo = (
    key: string,
    data: {
        readonly ContentLength?: number | undefined;
        readonly Size?: number | undefined;
        readonly ContentType?: string | undefined;
        readonly ETag?: string | undefined;
        readonly LastModified?: Date | undefined;
        readonly ContentEncoding?: string | undefined;
        readonly ChecksumSHA256?: string | undefined;
        readonly Metadata?: Readonly<Record<string, string>> | undefined;
    },
) => {
    const lastModified = data.LastModified === undefined ? undefined : Option.getOrUndefined(DateTime.make(data.LastModified));
    const digest = isSha256Base64(data.ChecksumSHA256) ? data.ChecksumSHA256 : undefined;
    return {
        key,
        size: ByteSize.bytes(data.ContentLength ?? data.Size ?? 0),
        ...(data.ContentType === undefined ? {} : { contentType: data.ContentType }),
        ...(data.ETag === undefined ? {} : { etag: data.ETag }),
        ...(lastModified === undefined ? {} : { lastModified }),
        ...(data.ContentEncoding === undefined ? {} : { contentEncoding: data.ContentEncoding }),
        ...(digest === undefined ? {} : { digest }),
        ...(data.Metadata === undefined ? {} : { metadata: data.Metadata }),
    };
};
const makeBackend: (config: S3Config) => Effect.Effect<Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>, never, Scope.Scope> = Effect.fnUntraced(function* ({
    bucket,
    endpoint,
    region,
    accessKeyId,
    secretAccessKey,
    forcePathStyle = true,
    publicEndpoint = Option.none(),
    sessionToken = Option.none(),
}: S3Config) {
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
                        ...Option.getOrUndefined(Option.map(sessionToken, (token) => ({ sessionToken: Redacted.value(token) }))),
                    },
                }),
        ),
        (opened) => Effect.sync(() => opened.destroy()),
    );
    const send = <Input extends ServiceInputTypes, Output extends ServiceOutputTypes>(operation: typeof StorageError.Operation.Type, command: $Command<Input, Output, S3ClientResolvedConfig, ServiceInputTypes, ServiceOutputTypes>, key?: string) =>
        Effect.tryPromise({ try: (abortSignal) => client.send(command, { abortSignal }), catch: s3Error(operation, key) });
    const head = (key: string) =>
        send('head', new HeadObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED' }), key).pipe(
            Effect.map((result) => Option.some(objectInfo(key, result))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
    return {
        objects: s3Store({ client, bucket, reservedPrefix: '' }),
        ...ObjectStorage.sigV4(bucket, { endpoint, publicEndpoint, region, accessKeyId, secretAccessKey, sessionToken }),
        head,
        get: Effect.fnUntraced(function* (key, options = {}) {
            const range = Option.getOrUndefined(Option.map(Option.fromUndefinedOr(options.range), ({ start, end }) => (end === undefined ? `bytes=${start}-` : `bytes=${start}-${end}`)));
            const result = yield* send('get', new GetObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED', Range: range, IfMatch: options.ifMatch }), key);
            const info = objectInfo(key, result.ContentRange === undefined ? result : { ...result, ChecksumSHA256: undefined });
            if (result.Body === undefined) {
                if ((result.ContentLength ?? 0) > 0) {
                    return yield* StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'get', key });
                }
                return ObjectStorage.read(info, Stream.empty);
            }
            const { Body } = result;
            return ObjectStorage.read(
                info,
                Stream.fromReadableStream<Uint8Array, StorageError>({
                    evaluate: () => Body.transformToWebStream(),
                    onError: s3Error('get', key),
                }),
            );
        }),
        put: Effect.fnUntraced(function* (key, body, options = {}) {
            const bytes = yield* ObjectStorage.toBytes(body);
            const result = yield* send(
                'put',
                new PutObjectCommand({
                    Bucket: bucket,
                    Key: key,
                    Body: bytes,
                    ContentType: options.contentType,
                    ContentEncoding: options.contentEncoding,
                    CacheControl: options.cacheControl,
                    IfNoneMatch: options.ifNoneMatch,
                    IfMatch: options.ifMatch,
                    Metadata: options.metadata === undefined ? undefined : { ...options.metadata },
                }),
                key,
            );
            return objectInfo(key, {
                ContentLength: bytes.byteLength,
                ContentType: options.contentType,
                ETag: result.ETag,
                ContentEncoding: options.contentEncoding,
                ChecksumSHA256: result.ChecksumSHA256,
                Metadata: options.metadata,
            });
        }),
        delete: (key) => send('delete', new DeleteObjectCommand({ Bucket: bucket, Key: key }), key).pipe(Effect.asVoid),
        deleteMany: (keys) =>
            Effect.forEach(
                Array.chunksOf(
                    keys.map((Key) => ({ Key })),
                    S3_BATCH_LIMIT,
                ),
                Effect.fnUntraced(function* (Objects) {
                    const result = yield* send('delete', new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects, Quiet: true } }));
                    const [failed] = result.Errors ?? [];
                    if (failed !== undefined) {
                        return yield* StorageError.of({
                            reason: s3Reason({ name: failed.Code }),
                            operation: 'delete',
                            ...(failed.Key === undefined ? {} : { key: failed.Key }),
                            cause: result.Errors,
                        });
                    }
                }),
                { discard: true },
            ),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
            const replaceMetadata = options.contentType !== undefined || options.metadata !== undefined;
            const source = replaceMetadata ? yield* send('copy', new HeadObjectCommand({ Bucket: bucket, Key: sourceKey }), sourceKey) : undefined;
            const contentType = options.contentType ?? source?.ContentType;
            const metadata = options.metadata === undefined ? source?.Metadata : { ...options.metadata };
            const copySource = [bucket, ...sourceKey.split('/')]
                .map(encodeURIComponent)
                .join('/')
                .replaceAll(/[!'()*]/gu, (ch) => `%${(ch.codePointAt(0) ?? 0).toString(16).toUpperCase()}`);
            const result = yield* send(
                'copy',
                new CopyObjectCommand({
                    Bucket: bucket,
                    Key: destinationKey,
                    CopySource: copySource,
                    IfNoneMatch: options.ifNoneMatch,
                    MetadataDirective: replaceMetadata ? 'REPLACE' : undefined,
                    ContentType: contentType,
                    ContentEncoding: source?.ContentEncoding,
                    CacheControl: source?.CacheControl,
                    ContentDisposition: source?.ContentDisposition,
                    ContentLanguage: source?.ContentLanguage,
                    Metadata: metadata,
                }),
                destinationKey,
            );
            return Option.getOrElse(yield* head(destinationKey), () => objectInfo(destinationKey, { ...result.CopyObjectResult, ContentLength: source?.ContentLength, ContentType: contentType, ContentEncoding: source?.ContentEncoding, Metadata: metadata }));
        }),
        list: (options = {}) => {
            const limit = options.limit === undefined ? undefined : Math.floor(options.limit);
            if (limit !== undefined && !(limit > 0)) {
                return Stream.empty;
            }
            const entries = Stream.unwrap(
                Effect.map(Effect.abortSignal, (abortSignal) =>
                    Stream.fromAsyncIterable(paginateListObjectsV2({ client, stopOnSameToken: true, ...(limit === undefined ? {} : { pageSize: Math.min(limit, S3_BATCH_LIMIT) }) }, { Bucket: bucket, Prefix: options.prefix, Delimiter: options.delimiter }, { abortSignal }), s3Error('list', options.prefix)),
                ),
            ).pipe(
                Stream.map((page) => [...(page.Contents ?? []).flatMap((item) => (item.Key === undefined ? [] : [{ _tag: 'Object' as const, info: objectInfo(item.Key, item) }])), ...(page.CommonPrefixes ?? []).flatMap((item) => (item.Prefix === undefined ? [] : [{ _tag: 'Prefix' as const, prefix: item.Prefix }]))]),
                Stream.flattenIterable,
            );
            return limit === undefined ? entries : Stream.take(entries, limit);
        },
        abortUpload: (key, UploadId) =>
            send('abort', new AbortMultipartUploadCommand({ Bucket: bucket, Key: key, UploadId }), key).pipe(
                Effect.asVoid,
                Effect.catchReason('StorageError', 'NotFound', () => Effect.void),
            ),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const S3 = {
    layer: (config: S3Config) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<S3Config>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
    env: (bucket: string) => ObjectStorage.layer(ObjectStorage.awsEnvConfig.pipe(Effect.flatMap((signing) => makeBackend({ bucket, ...signing })))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { S3 };
