import { type _Object, AbortMultipartUploadCommand, CopyObjectCommand, DeleteObjectCommand, DeleteObjectsCommand, GetObjectCommand, type GetObjectCommandOutput, HeadObjectCommand, type HeadObjectOutput, paginateListObjectsV2, S3Client, type S3ClientConfig, S3ServiceException } from '@aws-sdk/client-s3';
import { Upload } from '@aws-sdk/lib-storage';
import { Array, Effect, Function, Predicate, Redacted, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { isSha256Base64, resolveServedRange } from 'partial-content';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { SignatureV4 } from '#/signature-v4';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_KEYS = 1000;

// --- [TYPES] ---------------------------------------------------------------------------

const Parameters = ObjectInfo.Attributes.pipe(Schema.encodeKeys({ contentType: 'ContentType', contentEncoding: 'ContentEncoding', contentLanguage: 'ContentLanguage', contentDisposition: 'ContentDisposition', cacheControl: 'CacheControl', metadata: 'Metadata' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify(
    {
        NoSuchBucket: 'Unavailable',
        KeyTooLongError: 'InvalidKey',
        InvalidRange: 'RangeNotSatisfiable',
        ...Struct.Record(['NotFound', 'NoSuchKey', 'NoSuchUpload'], 'NotFound' as const),
        ...Struct.Record(['PreconditionFailed', 'ConditionalRequestConflict'], 'PreconditionFailed' as const),
        ...Struct.Record(['AccessDenied', 'AccountProblem', 'AllAccessDisabled', 'ExpiredToken', 'InvalidAccessKeyId', 'SignatureDoesNotMatch'], 'AccessDenied' as const),
        ...Struct.Record(['ProvisionedThroughputExceededException', 'RequestThrottled', 'RequestThrottledException', 'SlowDown', 'ThrottlingException', 'TooManyRequests', 'TooManyRequestsException'], 'Throttled' as const),
    },
    (cause) => (Predicate.isError(cause) ? { code: cause.name, ...(cause instanceof S3ServiceException && { status: cause.$metadata.httpStatusCode, headers: cause.$response?.headers }) } : { code: Predicate.hasProperty(cause, 'Code') && Predicate.isString(cause.Code) ? cause.Code : undefined }),
);
const encodeParameters = Schema.encodeSync(Parameters);
const decodeParameters = Schema.decodeSync(Parameters);
const toObjectInfo = (key: string, properties: HeadObjectOutput & Pick<_Object, 'Size'>, size = properties.ContentLength ?? properties.Size ?? 0) => ({
    ...decodeParameters(properties),
    key,
    size,
    etag: properties.ETag,
    digest: isSha256Base64(properties.ChecksumSHA256) ? properties.ChecksumSHA256 : undefined,
    lastModified: properties.LastModified,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const S3 = ObjectStorage.driver(
    Effect.fnUntraced(function* ({
        bucket,
        region,
        endpoint,
        publicEndpoint,
        forcePathStyle = endpoint !== undefined,
        credentials,
        client: settings,
    }: Pick<SignatureV4, 'bucket' | 'region' | 'publicEndpoint' | 'forcePathStyle'> & {
        readonly endpoint?: string | undefined;
        readonly credentials?: Exclude<SignatureV4['credentials'], Effect.Effect<unknown, unknown>> | undefined;
        readonly client?: Omit<S3ClientConfig, 'region' | 'endpoint' | 'forcePathStyle'> | undefined;
    }) {
        const client = yield* Effect.acquireRelease(
            Effect.sync(
                () =>
                    new S3Client({
                        requestChecksumCalculation: 'WHEN_REQUIRED',
                        ...settings,
                        region,
                        forcePathStyle,
                        ...(endpoint !== undefined && { endpoint }),
                        ...(credentials !== undefined && { credentials: { accessKeyId: Redacted.value(credentials.accessKeyId), secretAccessKey: Redacted.value(credentials.secretAccessKey), ...(credentials.sessionToken !== undefined && { sessionToken: Redacted.value(credentials.sessionToken) }) } }),
                    }),
            ),
            (opened) => Effect.sync(() => opened.destroy()),
        );
        const request = <A>(run: (options: { readonly abortSignal: AbortSignal }) => Promise<A>) => Effect.tryPromise({ try: (abortSignal) => run({ abortSignal }), catch: classify });
        const signature = new SignatureV4({
            bucket,
            region,
            publicEndpoint,
            forcePathStyle,
            endpoint: endpoint ?? client.config.endpointProvider({ Region: region }).url.href,
            credentials:
                credentials ??
                Effect.map(
                    request(() => client.config.credentials()),
                    ({ accessKeyId, secretAccessKey, sessionToken }) => ({ accessKeyId: Redacted.make(accessKeyId), secretAccessKey: Redacted.make(secretAccessKey), sessionToken: UndefinedOr.map(sessionToken, Redacted.make) }),
                ),
        });
        const head = (Key: string) =>
            Effect.map(
                request((options) => client.send(new HeadObjectCommand({ Bucket: bucket, Key, ChecksumMode: 'ENABLED' }), options)),
                (properties) => toObjectInfo(Key, properties),
            );
        return {
            head,
            get: (Key, { range, ifMatch }) =>
                Effect.map(
                    request((options) => client.send(new GetObjectCommand({ Bucket: bucket, Key, ChecksumMode: 'ENABLED', IfMatch: ifMatch, Range: UndefinedOr.map(range, ({ start, end = '' }) => `bytes=${start}-${end}`) }), options)),
                    ({ Body, ...properties }: Omit<GetObjectCommandOutput, 'Body'> & { readonly Body?: { readonly transformToWebStream: () => ReadableStream<Uint8Array> } }) => {
                        const partial = UndefinedOr.map(properties.ContentRange, resolveServedRange);
                        return {
                            info: toObjectInfo(Key, { ...properties, ChecksumSHA256: partial === undefined ? properties.ChecksumSHA256 : undefined }, partial?.totalSize),
                            range: partial?.served,
                            stream: UndefinedOr.match(Body, { onUndefined: () => Stream.empty, onDefined: (body) => Stream.fromReadableStream<Uint8Array, ReturnType<typeof classify>>({ evaluate: () => body.transformToWebStream(), onError: classify }) }),
                        };
                    },
                ),
            list: {
                limit: MAX_KEYS,
                entries: ({ prefix, delimiter }, pageSize) =>
                    Effect.map(Effect.abortSignal, (abortSignal) => Stream.fromAsyncIterable(paginateListObjectsV2({ client, stopOnSameToken: true, pageSize }, { Bucket: bucket, Prefix: prefix, Delimiter: delimiter }, { abortSignal }), classify)).pipe(
                        Stream.unwrap,
                        Stream.map(({ Contents = [], CommonPrefixes = [] }) => [...Contents.flatMap(({ Key, ...properties }) => (Key === undefined ? [] : [toObjectInfo(Key, properties)])), ...CommonPrefixes.map(Struct.get('Prefix')).filter(Predicate.isNotUndefined)]),
                        Stream.flattenIterable,
                    ),
            },
            put: Effect.fnUntraced(function* (Key, stream, { attributes, size, partSize, concurrency, condition }) {
                const context = yield* Effect.context<never>();
                const { ETag, ChecksumSHA256 } = yield* request(({ abortSignal }) =>
                    new Upload({
                        client,
                        partSize,
                        queueSize: concurrency,
                        params: {
                            ...encodeParameters(attributes),
                            Bucket: bucket,
                            Key,
                            Body: Stream.toReadableStreamWith(stream, context, { signal: abortSignal }),
                            ContentLength: size,
                            ...(size !== undefined && size <= partSize && { ChecksumAlgorithm: 'SHA256' }),
                            IfNoneMatch: condition.ifNoneMatch,
                            IfMatch: condition.ifMatch,
                        },
                        abortController: { signal: abortSignal, abort: Function.constVoid },
                    }).done(),
                );
                return { ...attributes, etag: ETag, digest: isSha256Base64(ChecksumSHA256) ? ChecksumSHA256 : undefined };
            }),
            copy: (source, Key, { attributes, replaces, condition }) =>
                Effect.map(
                    request((options) =>
                        client.send(new CopyObjectCommand({ ...(replaces && { ...encodeParameters(attributes), MetadataDirective: 'REPLACE' }), Bucket: bucket, Key, CopySource: `${bucket}/${encodeURIComponent(source.key)}`, CopySourceIfMatch: source.etag, IfNoneMatch: condition.ifNoneMatch }), options),
                    ),
                    ({ CopyObjectResult }) => ({ ...attributes, etag: CopyObjectResult?.ETag, digest: isSha256Base64(CopyObjectResult?.ChecksumSHA256) ? CopyObjectResult.ChecksumSHA256 : undefined, lastModified: CopyObjectResult?.LastModified }),
                ),
            delete: {
                limit: MAX_KEYS,
                run: (keys) =>
                    keys.length === 1
                        ? request((options) => client.send(new DeleteObjectCommand({ Bucket: bucket, Key: Array.headNonEmpty(keys) }), options))
                        : Effect.flatMap(
                              request((options) => client.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects: keys.map((Key) => ({ Key })), Quiet: true } }), options)),
                              ({ Errors = [] }) => Effect.forEach(Errors, (failure) => Effect.fail({ ...classify(failure), key: failure.Key }), { discard: true }),
                          ),
            },
            abortUpload: (Key, UploadId) => request((options) => client.send(new AbortMultipartUploadCommand({ Bucket: bucket, Key, UploadId }), options)),
            endpoint: signature.bucketUrl,
            sign: signature.sign,
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { S3 };
