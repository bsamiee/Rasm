import {
    type _Object,
    type $Command,
    AbortMultipartUploadCommand,
    CopyObjectCommand,
    DeleteObjectCommand,
    DeleteObjectsCommand,
    GetObjectCommand,
    type GetObjectCommandOutput,
    HeadObjectCommand,
    type HeadObjectOutput,
    paginateListObjectsV2,
    S3Client,
    type S3ClientResolvedConfig,
    S3ServiceException,
    type ServiceInputTypes,
    type ServiceOutputTypes,
} from '@aws-sdk/client-s3';
import { Upload } from '@aws-sdk/lib-storage';
import { Array, ByteSize, Config, DateTime, Effect, Function, Option, Predicate, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { isSha256Base64 } from 'partial-content';
import { s3Store } from 'partial-content/s3';
import { ObjectStorageError } from '#/errors';
import { Provider } from '#/providers/provider';
import { SigV4 } from '#/providers/sigv4';
import { ObjectStorage } from '#/storage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const S3_BATCH_LIMIT = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify(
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const layers = Provider.layers(
    Effect.fnUntraced(function* ({ bucket, forcePathStyle = true, ...config }: Config.Success<typeof ObjectStorage.awsEnvConfig> & { readonly bucket: string; readonly forcePathStyle?: boolean }) {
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
        const send = <Input extends ServiceInputTypes, Output extends ServiceOutputTypes>(operation: ObjectStorageError['operation'], command: $Command<Input, Output, S3ClientResolvedConfig, ServiceInputTypes, ServiceOutputTypes>, key?: string) =>
            Effect.tryPromise({ try: (abortSignal) => client.send(command, { abortSignal }), catch: fail(operation, key) });
        const head = (key: string) =>
            send('head', new HeadObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED' }), key).pipe(
                Effect.map((result) => Option.some(objectInfo(key, result))),
                Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
            );
        return yield* ObjectStorage.make({
            objects: s3Store({ client, bucket, reservedPrefix: '' }),
            ...SigV4.make(bucket, config),
            head,
            get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
                const result: Omit<GetObjectCommandOutput, 'Body'> & { readonly Body?: { readonly transformToWebStream: () => ReadableStream<Uint8Array> } } = yield* send(
                    'get',
                    new GetObjectCommand({ Bucket: bucket, Key: key, ChecksumMode: 'ENABLED', Range: UndefinedOr.map(range, ({ start, end }) => `bytes=${start}-${end ?? ''}`), IfMatch: ifMatch }),
                    key,
                ).pipe(
                    Effect.filterOrFail(
                        (sent) => sent.Body !== undefined || (sent.ContentLength ?? 0) <= 0,
                        () => ObjectStorageError.of({ _tag: 'Unavailable' }, 'get', key)(),
                    ),
                );
                return {
                    info: objectInfo(key, { ...result, ...(result.ContentRange !== undefined && { ChecksumSHA256: undefined }) }),
                    stream: UndefinedOr.match(result.Body, { onUndefined: () => Stream.empty, onDefined: (body) => Stream.fromReadableStream<Uint8Array, ObjectStorageError>({ evaluate: () => body.transformToWebStream(), onError: fail('get', key) }) }),
                };
            }),
            put: Effect.fnUntraced(function* (key, stream, options) {
                const context = yield* Effect.context<never>();
                yield* Effect.tryPromise({
                    try: (signal) =>
                        new Upload({
                            client,
                            params: {
                                Bucket: bucket,
                                Key: key,
                                Body: Stream.toReadableStreamWith(stream, context, { signal }),
                                ContentLength: UndefinedOr.map(options.size, ByteSize.toNumberUnsafe),
                                ContentType: options.contentType,
                                ContentEncoding: options.contentEncoding,
                                CacheControl: options.cacheControl,
                                IfNoneMatch: options.ifNoneMatch,
                                IfMatch: options.ifMatch,
                                Metadata: options.metadata,
                            },
                            abortController: { signal, abort: Function.constVoid },
                        }).done(),
                    catch: fail('put', key),
                });
                return yield* head(key).pipe(Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', key))));
            }),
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
                (options.contentType !== undefined || options.metadata !== undefined ? Effect.asSome(send('copy', new HeadObjectCommand({ Bucket: bucket, Key: sourceKey }), sourceKey)) : Effect.succeedNone).pipe(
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
            abortUpload: (key, UploadId) => send('abort', new AbortMultipartUploadCommand({ Bucket: bucket, Key: key, UploadId }), key).pipe(Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.void)),
        });
    }),
);
const S3 = { ...layers, env: (bucket: string) => layers.layerConfig(Config.map(ObjectStorage.awsEnvConfig, (config) => ({ bucket, ...config }))) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { S3 };
