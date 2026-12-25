import { type _Object, AbortMultipartUploadCommand, CopyObjectCommand, DeleteObjectsCommand, GetObjectCommand, type GetObjectCommandOutput, HeadObjectCommand, type HeadObjectOutput, paginateListObjectsV2, S3Client, type S3ClientConfig, S3ServiceException } from '@aws-sdk/client-s3';
import { Upload } from '@aws-sdk/lib-storage';
import { Effect, Function, Predicate, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { isSha256Base64, resolveServedRange } from 'partial-content';
import { encodeKeyPath } from 'partial-content/http';
import { ObjectStorageError } from '#/errors';
import { SignatureV4 } from '#/signature-v4';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_KEYS = 1000;
const parameters = { contentType: 'ContentType', contentEncoding: 'ContentEncoding', contentLanguage: 'ContentLanguage', contentDisposition: 'ContentDisposition', cacheControl: 'CacheControl', metadata: 'Metadata' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify(
    {
        NoSuchBucket: 'Unavailable',
        KeyTooLongError: 'InvalidKey',
        InvalidRange: 'RangeNotSatisfiable',
        ObjectNotFoundError: 'InvalidKey',
        ...Struct.Record(['NotFound', 'NoSuchKey', 'NoSuchUpload'], 'NotFound' as const),
        ...Struct.Record(['PreconditionFailed', 'ConditionalRequestConflict'], 'PreconditionFailed' as const),
        ...Struct.Record(['AccessDenied', 'AccountProblem', 'AllAccessDisabled', 'ExpiredToken', 'InvalidAccessKeyId', 'SignatureDoesNotMatch'], 'AccessDenied' as const),
        ...Struct.Record(['ProvisionedThroughputExceededException', 'RequestThrottled', 'RequestThrottledException', 'SlowDown', 'ThrottlingException', 'TooManyRequests', 'TooManyRequestsException'], 'Throttled' as const),
    },
    (cause) => (Predicate.isError(cause) ? { code: cause.name, ...(cause instanceof S3ServiceException && { status: cause.$metadata.httpStatusCode, headers: cause.$response?.headers }) } : { code: Predicate.hasProperty(cause, 'Code') && Predicate.isString(cause.Code) ? cause.Code : undefined }),
);
const describe = (key: string, held: HeadObjectOutput & Pick<_Object, 'Size'>, size = held.ContentLength ?? held.Size ?? 0) => ({
    key,
    size,
    contentType: held.ContentType,
    contentEncoding: held.ContentEncoding,
    contentLanguage: held.ContentLanguage,
    contentDisposition: held.ContentDisposition,
    cacheControl: held.CacheControl,
    etag: held.ETag,
    digest: isSha256Base64(held.ChecksumSHA256) ? held.ChecksumSHA256 : undefined,
    lastModified: held.LastModified,
    metadata: held.Metadata,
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
        client.middlewareStack.add(
            (next) => (command) => {
                encodeKeyPath(`${bucket}/${('Key' in command.input ? command.input.Key : undefined) ?? ''}`, { keys: 'verbatim' });
                return next(command);
            },
            { step: 'initialize' },
        );
        const request = <A>(run: (options: { readonly abortSignal: AbortSignal }) => Promise<A>) => Effect.tryPromise({ try: (abortSignal) => run({ abortSignal }), catch: fail });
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
                (held) => describe(Key, held),
            );
        return {
            head,
            get: (Key, { range, ifMatch }) =>
                Effect.map(
                    request((options) => client.send(new GetObjectCommand({ Bucket: bucket, Key, ChecksumMode: 'ENABLED', IfMatch: ifMatch, Range: UndefinedOr.map(range, ({ start, end = '' }) => `bytes=${start}-${end}`) }), options)),
                    ({ Body, ...held }: Omit<GetObjectCommandOutput, 'Body'> & { readonly Body?: { readonly transformToWebStream: () => ReadableStream<Uint8Array> } }) => {
                        const partial = UndefinedOr.map(held.ContentRange, resolveServedRange);
                        return {
                            info: describe(Key, { ...held, ChecksumSHA256: partial === undefined ? held.ChecksumSHA256 : undefined }, partial?.totalSize),
                            range: partial?.served,
                            stream: UndefinedOr.match(Body, { onUndefined: () => Stream.empty, onDefined: (body) => Stream.fromReadableStream<Uint8Array, ReturnType<typeof fail>>({ evaluate: () => body.transformToWebStream(), onError: fail }) }),
                        };
                    },
                ),
            list: {
                entries: ({ prefix, delimiter }, pageSize) =>
                    Effect.map(Effect.abortSignal, (abortSignal) => Stream.fromAsyncIterable(paginateListObjectsV2({ client, stopOnSameToken: true, pageSize: Math.min(pageSize, MAX_KEYS) }, { Bucket: bucket, Prefix: prefix, Delimiter: delimiter }, { abortSignal }), fail)).pipe(
                        Stream.unwrap,
                        Stream.map(({ Contents = [], CommonPrefixes = [] }) => [...Contents.flatMap(({ Key, ...held }) => (Key === undefined ? [] : [describe(Key, held)])), ...CommonPrefixes.map(Struct.get('Prefix')).filter(Predicate.isNotUndefined)]),
                        Stream.flattenIterable,
                    ),
            },
            put: Effect.fnUntraced(function* (Key, stream, { attributes, size, partSize, concurrency, condition }) {
                const context = yield* Effect.context<never>();
                yield* request(({ abortSignal }) =>
                    new Upload({
                        client,
                        partSize,
                        queueSize: concurrency,
                        params: {
                            ...Struct.renameKeys(attributes, parameters),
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
                return yield* head(Key);
            }),
            copy: (sourceKey, Key, { attributes, condition }) =>
                request((options) => client.send(new CopyObjectCommand({ ...(attributes !== undefined && { ...Struct.renameKeys(attributes, parameters), MetadataDirective: 'REPLACE' }), Bucket: bucket, Key, CopySource: `${bucket}/${encodeURIComponent(sourceKey)}`, IfNoneMatch: condition.ifNoneMatch }), options)),
            delete: {
                limit: MAX_KEYS,
                run: (keys) =>
                    Effect.flatMap(
                        request((options) => client.send(new DeleteObjectsCommand({ Bucket: bucket, Delete: { Objects: keys.map((Key) => ({ Key })), Quiet: true } }), options)),
                        ({ Errors = [] }) => Effect.forEach(Errors, (refused) => Effect.fail({ ...fail(refused), key: refused.Key }), { discard: true }),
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
