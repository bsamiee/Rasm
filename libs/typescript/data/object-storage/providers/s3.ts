import {
    type _Object,
    type $Command,
    AbortMultipartUploadCommand,
    CopyObjectCommand,
    DeleteObjectCommand,
    DeleteObjectsCommand,
    GetObjectCommand,
    HeadObjectCommand,
    type HeadObjectOutput,
    paginateListObjectsV2,
    PutObjectCommand,
    S3Client,
    type S3ClientResolvedConfig,
    S3ServiceException,
    type ServiceInputTypes,
    type ServiceOutputTypes,
} from '@aws-sdk/client-s3';
import { Array, ByteSize, Config, DateTime, Effect, Layer, Option, Predicate, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { isSha256Base64 } from 'partial-content';
import { s3Store } from 'partial-content/s3';
import { StorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type S3Config = Config.Success<typeof ObjectStorage.awsEnvConfig> & { readonly bucket: string; readonly forcePathStyle?: boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const S3_BATCH_LIMIT = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = StorageError.classify(
    {
        NoSuchBucket: 'Unavailable',
        KeyTooLongError: 'InvalidKey',
        NotFound: 'NotFound',
        NoSuchKey: 'NotFound',
        NoSuchUpload: 'NotFound',
        PreconditionFailed: 'PreconditionFailed',
        ConditionalRequestConflict: 'PreconditionFailed',
        InvalidRange: 'RangeNotSatisfiable',
        AccessDenied: 'AccessDenied',
        AccountProblem: 'AccessDenied',
        AllAccessDisabled: 'AccessDenied',
        ExpiredToken: 'AccessDenied',
        InvalidAccessKeyId: 'AccessDenied',
        SignatureDoesNotMatch: 'AccessDenied',
        ProvisionedThroughputExceededException: 'Throttled',
        RequestThrottled: 'Throttled',
        RequestThrottledException: 'Throttled',
        SlowDown: 'Throttled',
        ThrottlingException: 'Throttled',
        TooManyRequests: 'Throttled',
        TooManyRequestsException: 'Throttled',
    },
    (cause) => (cause instanceof S3ServiceException ? { status: cause.$metadata.httpStatusCode, code: cause.name, headers: cause.$response?.headers } : { code: Predicate.hasProperty(cause, 'Code') && Predicate.isString(cause.Code) ? cause.Code : undefined }),
);
const objectInfo = (key: string, data: Partial<HeadObjectOutput & _Object>) => ({
    key,
    size: ByteSize.bytes(data.ContentLength ?? data.Size ?? 0),
    contentType: data.ContentType,
    etag: data.ETag,
    lastModified: Option.fromUndefinedOr(data.LastModified).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
    contentEncoding: data.ContentEncoding,
    digest: Option.getOrUndefined(Option.liftPredicate(data.ChecksumSHA256, isSha256Base64)),
    metadata: data.Metadata,
});
const makeBackend = Effect.fnUntraced(function* ({ bucket, forcePathStyle = true, ...config }: S3Config) {
    const client = yield* Effect.acquireRelease(
        Effect.sync(
            () =>
                new S3Client({
                    forcePathStyle,
                    requestChecksumCalculation: 'WHEN_REQUIRED',
                    endpoint: config.endpoint,
                    region: config.region,
                    credentials: {
                        accessKeyId: Redacted.value(config.accessKeyId),
                        secretAccessKey: Redacted.value(config.secretAccessKey),
                        ...config.sessionToken.pipe(
                            Option.map((token) => ({ sessionToken: Redacted.value(token) })),
                            Option.getOrUndefined,
                        ),
                    },
                }),
        ),
        (opened) => Effect.sync(() => opened.destroy()),
    );
    const send = <Input extends ServiceInputTypes, Output extends ServiceOutputTypes>(operation: StorageError['operation'], command: $Command<Input, Output, S3ClientResolvedConfig, ServiceInputTypes, ServiceOutputTypes>, key?: string) =>
        Effect.tryPromise({ try: (abortSignal) => client.send(command, { abortSignal }), catch: fail(operation, key) });
    return yield* ObjectStorage.make({
        objects: s3Store({ client, bucket, reservedPrefix: '' }),
        ...ObjectStorage.sigV4(bucket, config),
        head: (key) =>
            send('head', new HeadObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED' }), key).pipe(
                Effect.map((result) => Option.some(objectInfo(key, result))),
                Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
            ),
        get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
            const result = yield* send('get', new GetObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED', Range: UndefinedOr.map(range, ({ start, end }) => `bytes=${start}-${end ?? ''}`), IfMatch: ifMatch }), key);
            yield* Effect.when(StorageError.of({ _tag: 'Unavailable' }, 'get', key)(), Effect.succeed(result.Body === undefined && (result.ContentLength ?? 0) > 0));
            return {
                info: objectInfo(key, { ...result, ...(result.ContentRange !== undefined && { ChecksumSHA256: undefined }) }),
                stream: Option.match(Option.fromUndefinedOr(result.Body), {
                    onNone: () => Stream.empty,
                    onSome: (body) => Stream.fromReadableStream<Uint8Array, StorageError>({ evaluate: () => body.transformToWebStream(), onError: fail('get', key) }),
                }),
            };
        }),
        put: (key, bytes, options) =>
            send('put', new PutObjectCommand({ Bucket: bucket, Key: key, Body: bytes, ContentType: options.contentType, ContentEncoding: options.contentEncoding, CacheControl: options.cacheControl, IfNoneMatch: options.ifNoneMatch, IfMatch: options.ifMatch, Metadata: options.metadata }), key).pipe(
                Effect.map(({ ETag, ChecksumSHA256 }) => objectInfo(key, { ContentLength: bytes.byteLength, ContentType: options.contentType, ETag, ContentEncoding: options.contentEncoding, ChecksumSHA256, Metadata: options.metadata })),
            ),
        delete: (key) => send('delete', new DeleteObjectCommand({ Bucket: bucket, Key: key }), key),
        deleteMany: (keys) =>
            Effect.forEach(
                Array.chunksOf(
                    keys.map((Key) => ({ Key })),
                    S3_BATCH_LIMIT,
                ),
                (Objects) =>
                    send('delete', new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects, Quiet: true } })).pipe(
                        Effect.map(({ Errors = [] }) => Errors),
                        Effect.filterOrFail(Array.isReadonlyArrayEmpty, ([entry]) => fail('delete', entry?.Key)(entry)),
                    ),
                { discard: true },
            ),
        copy: (sourceKey, destinationKey, options) =>
            send('copy', new HeadObjectCommand({ Bucket: bucket, Key: sourceKey }), sourceKey).pipe(
                Effect.when(Effect.succeed(options.contentType !== undefined || options.metadata !== undefined)),
                Effect.map(Option.map((source) => ({ ...Struct.pick(source, ['ContentEncoding', 'CacheControl', 'ContentDisposition', 'ContentLanguage']), ContentType: options.contentType ?? source.ContentType, Metadata: options.metadata ?? source.Metadata, MetadataDirective: 'REPLACE' as const }))),
                Effect.flatMap((source) => send('copy', new CopyObjectCommand({ ...Option.getOrUndefined(source), Bucket: bucket, Key: destinationKey, CopySource: `${bucket}/${encodeURIComponent(sourceKey)}`, IfNoneMatch: options.ifNoneMatch }), destinationKey)),
            ),
        list: ({ prefix, delimiter, limit }) =>
            Effect.abortSignal.pipe(
                Effect.map((abortSignal) => Stream.fromAsyncIterable(paginateListObjectsV2({ client, stopOnSameToken: true, pageSize: Math.min(limit, S3_BATCH_LIMIT) }, { Bucket: bucket, Prefix: prefix, Delimiter: delimiter }, { abortSignal }), fail('list', prefix))),
                Stream.unwrap,
                Stream.map((page) => [...(page.Contents ?? []).flatMap((item) => (item.Key === undefined ? [] : [objectInfo(item.Key, item)])), ...(page.CommonPrefixes ?? []).map(Struct.get('Prefix')).filter(Predicate.isNotUndefined)]),
                Stream.flattenIterable,
            ),
        abortUpload: (key, UploadId) => send('abort', new AbortMultipartUploadCommand({ Bucket: bucket, Key: key, UploadId }), key).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.void)),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const S3 = {
    layer: (config: S3Config) => Layer.effect(ObjectStorage, makeBackend(config)),
    layerConfig: (config: Config.Wrap<S3Config>) => Config.unwrap(config).pipe(Effect.flatMap(makeBackend), Layer.effect(ObjectStorage)),
    env: (bucket: string) =>
        ObjectStorage.awsEnvConfig.pipe(
            Effect.flatMap((config) => makeBackend({ bucket, ...config })),
            Layer.effect(ObjectStorage),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { S3 };
