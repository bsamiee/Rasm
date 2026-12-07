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
import { Array, Boolean, ByteSize, Config, DateTime, Effect, Match, Option, Record, Redacted, type Scope, Stream, UndefinedOr } from 'effect';
import { isSha256Base64 } from 'partial-content';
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

const s3Reason = ({ name, status, throttling = false, headers }: { readonly name?: string | undefined; readonly status?: number | undefined; readonly throttling?: boolean | undefined; readonly headers?: Record.ReadonlyRecord<string, string> | undefined }): StorageError['reason'] =>
    Match.value({ name, status, throttling }).pipe(
        Match.when({ name: 'NoSuchBucket' }, () => ({ _tag: 'Unavailable' as const })),
        Match.when({ name: 'KeyTooLongError' }, () => ({ _tag: 'InvalidKey' as const })),
        Match.whenOr({ status: 404 }, { name: 'NotFound' }, { name: 'NoSuchKey' }, { name: 'NoSuchUpload' }, () => ({ _tag: 'NotFound' as const })),
        Match.whenOr({ status: 412 }, { name: 'PreconditionFailed' }, { name: 'ConditionalRequestConflict' }, () => ({ _tag: 'PreconditionFailed' as const })),
        Match.when(
            (input) => input.status === 401 || input.status === 403 || (input.name !== undefined && ACCESS_DENIED_CODES.has(input.name)),
            () => ({ _tag: 'AccessDenied' as const }),
        ),
        Match.whenOr({ status: 416 }, { name: 'InvalidRange' }, () => ({ _tag: 'Unsupported' as const, detail: 'range is unsatisfiable' })),
        Match.when(
            (input) => input.status === 429 || input.status === 503 || input.throttling || (input.name !== undefined && THROTTLED_CODES.has(input.name)),
            () => {
                const rawRetry = headers === undefined ? undefined : Record.toEntries(headers).find(([header]) => header.toLowerCase() === 'retry-after')?.[1];
                return { _tag: 'Throttled' as const, retryAfter: ObjectStorage.retryAfter(rawRetry) };
            },
        ),
        Match.orElse(() => ({ _tag: 'Unavailable' as const })),
    );
const s3Error =
    (operation: StorageError['operation'], key?: string) =>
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
        readonly Metadata?: Record.ReadonlyRecord<string, string> | undefined;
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
                        ...Option.match(sessionToken, { onNone: () => ({}), onSome: (token) => ({ sessionToken: Redacted.value(token) }) }),
                    },
                }),
        ),
        (opened) => Effect.sync(() => opened.destroy()),
    );
    const send = <Input extends ServiceInputTypes, Output extends ServiceOutputTypes>(operation: StorageError['operation'], command: $Command<Input, Output, S3ClientResolvedConfig, ServiceInputTypes, ServiceOutputTypes>, key?: string) =>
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
            const range = UndefinedOr.map(options.range, ({ start, end }) => (end === undefined ? `bytes=${start}-` : `bytes=${start}-${end}`));
            const result = yield* send('get', new GetObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED', Range: range, IfMatch: options.ifMatch }), key);
            const info = objectInfo(key, result.ContentRange === undefined ? result : { ...result, ChecksumSHA256: undefined });
            return yield* Option.fromUndefinedOr(result.Body).pipe(
                Option.match({
                    onNone: () =>
                        Boolean.match((result.ContentLength ?? 0) > 0, {
                            onTrue: () => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'get', key }),
                            onFalse: () => Effect.succeed(ObjectStorage.read(info, Stream.empty)),
                        }),
                    onSome: (body) =>
                        Effect.succeed(
                            ObjectStorage.read(
                                info,
                                Stream.fromReadableStream<Uint8Array, StorageError>({
                                    evaluate: () => body.transformToWebStream(),
                                    onError: s3Error('get', key),
                                }),
                            ),
                        ),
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
                    yield* Option.fromUndefinedOr(failed).pipe(
                        Option.match({
                            onNone: () => Effect.void,
                            onSome: (entry) =>
                                StorageError.of({
                                    reason: s3Reason({ name: entry.Code }),
                                    operation: 'delete',
                                    ...(entry.Key === undefined ? {} : { key: entry.Key }),
                                    cause: result.Errors,
                                }),
                        }),
                    );
                }),
                { discard: true },
            ),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
            const replaceMetadata = options.contentType !== undefined || options.metadata !== undefined;
            const source = replaceMetadata ? yield* send('copy', new HeadObjectCommand({ Bucket: bucket, Key: sourceKey }), sourceKey) : undefined;
            const contentType = options.contentType ?? source?.ContentType;
            const metadata = options.metadata === undefined ? source?.Metadata : { ...options.metadata };
            const copySource = ObjectStorage.encodePath([bucket, ...sourceKey.split('/')]);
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
        list: ({ prefix, delimiter, limit } = {}) =>
            Effect.abortSignal.pipe(
                Effect.map((abortSignal) => Stream.fromAsyncIterable(paginateListObjectsV2({ client, stopOnSameToken: true, ...(limit === undefined ? {} : { pageSize: Math.min(limit, S3_BATCH_LIMIT) }) }, { Bucket: bucket, Prefix: prefix, Delimiter: delimiter }, { abortSignal }), s3Error('list', prefix))),
                Stream.unwrap,
                Stream.map((page) => [...(page.Contents ?? []).flatMap((item) => (item.Key === undefined ? [] : [{ _tag: 'Object' as const, info: objectInfo(item.Key, item) }])), ...(page.CommonPrefixes ?? []).flatMap((item) => (item.Prefix === undefined ? [] : [{ _tag: 'Prefix' as const, prefix: item.Prefix }]))]),
                Stream.flattenIterable,
            ),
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
