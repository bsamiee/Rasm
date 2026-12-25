import { Readable } from 'node:stream';
import { type BlobClient, type BlobGenerateSasUrlOptions, type BlobGetPropertiesResponse, BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { DateTime, Duration, Effect, Predicate, Record, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { resolveServedRange } from 'partial-content';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_RESULTS = 5000;
const uploadNames = { contentType: 'blobContentType', contentEncoding: 'blobContentEncoding', contentLanguage: 'blobContentLanguage', contentDisposition: 'blobContentDisposition', cacheControl: 'blobCacheControl' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify(
    {
        BlobNotFound: 'NotFound',
        ContainerNotFound: 'Unavailable',
        ConditionNotMet: 'PreconditionFailed',
        BlobAlreadyExists: 'PreconditionFailed',
        InvalidBlockList: 'PreconditionFailed',
        InvalidRange: 'RangeNotSatisfiable',
        AuthorizationFailure: 'AccessDenied',
        AuthorizationPermissionMismatch: 'AccessDenied',
        ServerBusy: 'Throttled',
        OperationTimedOut: 'Throttled',
        RangeError: 'Unsupported',
    },
    (cause) => (isRestError(cause) ? { status: cause.statusCode, code: cause.code ?? cause.response?.headers.get('x-ms-error-code'), headers: cause.response?.headers } : { code: Predicate.isError(cause) ? cause.name : undefined }),
);
const request = <A>(run: (options: { readonly abortSignal: AbortSignal }) => Promise<A>) => Effect.tryPromise({ try: (abortSignal) => run({ abortSignal }), catch: classify });
const toObjectInfo = (key: string, properties: Pick<BlobGetPropertiesResponse, keyof typeof uploadNames | 'contentLength' | 'etag' | 'lastModified' | 'metadata'>, size = properties.contentLength ?? 0) => ({
    ...Record.map(uploadNames, (_, name) => properties[name]),
    key,
    size,
    etag: properties.etag,
    lastModified: properties.lastModified,
    metadata: properties.metadata,
});
const toUploadOptions = ({ metadata, ...attributes }: typeof ObjectInfo.Attributes.Type) => ({ ...UndefinedOr.map(metadata, (properties) => ({ metadata: { ...properties } })), blobHTTPHeaders: Struct.renameKeys(attributes, uploadNames) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = ObjectStorage.driver(
    Effect.fnUntraced(function* (config: { readonly containerClient: ContainerClient } | { readonly container: string; readonly connectionString: Redacted.Redacted; readonly options?: StoragePipelineOptions }) {
        const containerClient =
            'containerClient' in config ? config.containerClient : yield* Effect.try({ try: () => BlobServiceClient.fromConnectionString(Redacted.value(config.connectionString), config.options).getContainerClient(config.container), catch: ObjectStorageError.from({ _tag: 'Unavailable' }, 'endpoint') });
        const blobClient = (key: string) => containerClient.getBlobClient(key);
        const head = (key: string) =>
            Effect.map(
                request((options) => blobClient(key).getProperties(options)),
                (properties) => toObjectInfo(key, properties),
            );
        const signedUrl = (client: BlobClient, permissions: string, expiresAt: DateTime.Utc, response: BlobGenerateSasUrlOptions = {}) => request(() => client.generateSasUrl({ ...response, permissions: BlobSASPermissions.parse(permissions), expiresOn: DateTime.toDateUtc(expiresAt) }));
        return {
            head,
            get: (key, { range, ifMatch }) =>
                Effect.flatMap(
                    request((options) =>
                        blobClient(key).download(
                            range?.start,
                            UndefinedOr.map(range?.end, (end) => end - (range?.start ?? 0) + 1),
                            { ...options, conditions: { ...(ifMatch !== undefined && { ifMatch }) } },
                        ),
                    ),
                    (properties) => {
                        const partial = UndefinedOr.map(properties.contentRange, resolveServedRange);
                        const stream = UndefinedOr.match(properties.readableStreamBody, { onUndefined: () => Stream.empty, onDefined: (body) => fromReadable<Uint8Array, ReturnType<typeof classify>>({ evaluate: () => body, onError: classify }) });
                        return range === undefined || partial?.served !== undefined
                            ? Effect.succeed({ info: toObjectInfo(key, properties, partial?.totalSize), range: partial?.served, stream })
                            : Effect.failSync(() => {
                                  properties.readableStreamBody?.destroy();
                                  return { _tag: 'RangeNotSatisfiable' as const };
                              });
                    },
                ),
            list: {
                entries: ({ prefix, delimiter }, pageSize) =>
                    Effect.map(Effect.abortSignal, (abortSignal) => {
                        const options = { abortSignal, includeMetadata: true, ...(prefix !== undefined && { prefix }) };
                        const page = { maxPageSize: Math.min(pageSize, MAX_RESULTS) };
                        return delimiter === undefined
                            ? Stream.fromAsyncIterable(containerClient.listBlobsFlat(options).byPage(page), classify).pipe(Stream.map(({ segment }) => segment.blobItems))
                            : Stream.fromAsyncIterable(containerClient.listBlobsByHierarchy(delimiter, options).byPage(page), classify).pipe(Stream.map(({ segment }) => [...(segment.blobPrefixes ?? []).map(Struct.get('name')), ...segment.blobItems]));
                    }).pipe(
                        Stream.unwrap,
                        Stream.flattenIterable,
                        Stream.map((item) => (Predicate.isString(item) ? item : toObjectInfo(item.name, { ...item.properties, etag: `"${item.properties.etag}"`, ...(item.metadata !== undefined && { metadata: item.metadata }) }))),
                    ),
            },
            put: Effect.fnUntraced(function* (key, stream, { attributes, size, partSize, concurrency, condition }) {
                const context = yield* Effect.context<never>();
                const client = containerClient.getBlockBlobClient(key);
                const described = { ...toUploadOptions(attributes), conditions: condition };
                const { etag, lastModified } = yield* size !== undefined && size <= partSize
                    ? Effect.flatMap(Stream.mkUint8Array(stream), (body) => request((options) => client.upload(body, body.byteLength, { ...options, ...described })))
                    : request((options) => client.uploadStream(Readable.fromWeb(Stream.toReadableStreamWith(stream, context, { signal: options.abortSignal })), partSize, concurrency, { ...options, ...described }));
                return { ...attributes, etag, lastModified };
            }),
            copy: Effect.fnUntraced(function* (source, key, { attributes, replaces, condition }) {
                const client = blobClient(source.key);
                const { credential, url } = client;
                const readable = yield* credential instanceof StorageSharedKeyCredential
                    ? DateTime.now.pipe(
                          Effect.map(DateTime.add({ hours: 1 })),
                          Effect.flatMap((expiresAt) => signedUrl(client, 'r', expiresAt)),
                      )
                    : Effect.succeed(url);
                const token = yield* 'getToken' in credential ? request((options) => credential.getToken(StorageOAuthScopes, options)) : Effect.succeed(null);
                const { etag, lastModified } = yield* request((options) =>
                    containerClient
                        .getBlockBlobClient(key)
                        .syncUploadFromURL(readable, { ...options, ...toUploadOptions(replaces ? attributes : {}), conditions: condition, sourceConditions: { ...(source.etag !== undefined && { ifMatch: source.etag }) }, ...(token !== null && { sourceAuthorization: { scheme: 'Bearer', value: token.token } }) }),
                );
                return { ...attributes, etag, lastModified };
            }),
            delete: { limit: 1, run: ([key]) => request((options) => blobClient(key).deleteIfExists(options)) },
            endpoint: Effect.sync(() => new URL(containerClient.url)),
            sign: {
                maxExpiry: Duration.infinity,
                run: Effect.fnUntraced(function* (target, { attributes, size, overwrite, expiresAt }) {
                    const { permissions, headers, response } = yield* PresignedUrl.Request.matchOrElse(
                        target,
                        {
                            GetObject: () => Effect.succeed({ permissions: 'r', headers: {}, response: Struct.omit(attributes, ['metadata']) }),
                            PutObject: () =>
                                size === undefined
                                    ? Effect.succeed({ permissions: overwrite ? 'cw' : 'c', headers: { 'x-ms-blob-type': 'BlockBlob', ...ObjectInfo.headers(attributes, { attribute: 'x-ms-blob-', metadata: 'x-ms-meta-' }) }, response: {} })
                                    : Effect.fail({ _tag: 'Unsupported' as const, detail: 'no signed URL of Azure limits a size, so leave size out' }),
                            DeleteObject: () => Effect.succeed({ permissions: 'd', headers: {}, response: {} }),
                        },
                        () => Effect.fail({ _tag: 'Unsupported' as const }),
                    );
                    return { url: yield* signedUrl(blobClient(target.key), permissions, expiresAt, response), headers };
                }),
            },
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
