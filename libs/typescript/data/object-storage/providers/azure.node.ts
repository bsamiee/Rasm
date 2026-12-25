import { Readable } from 'node:stream';
import { type BlobGenerateSasUrlOptions, type BlobGetPropertiesResponse, BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { DateTime, Duration, Effect, Predicate, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { resolveServedRange } from 'partial-content';
import { encodeKeyPath } from 'partial-content/http';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_RESULTS = 5000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify(
    {
        BlobNotFound: 'NotFound',
        ContainerNotFound: 'Unavailable',
        ConditionNotMet: 'PreconditionFailed',
        BlobAlreadyExists: 'PreconditionFailed',
        InvalidRange: 'RangeNotSatisfiable',
        AuthorizationFailure: 'AccessDenied',
        AuthorizationPermissionMismatch: 'AccessDenied',
        ServerBusy: 'Throttled',
        OperationTimedOut: 'Throttled',
        ObjectNotFoundError: 'InvalidKey',
        RangeError: 'Unsupported',
    },
    (cause) => (isRestError(cause) ? { status: cause.statusCode, code: cause.code ?? cause.response?.headers.get('x-ms-error-code'), headers: cause.response?.headers } : { code: Predicate.isError(cause) ? cause.name : undefined }),
);
const request = <A>(run: (options: { readonly abortSignal: AbortSignal }) => Promise<A>) => Effect.tryPromise({ try: (abortSignal) => run({ abortSignal }), catch: classify });
const describe = (key: string, held: Pick<BlobGetPropertiesResponse, 'contentLength' | 'contentType' | 'contentEncoding' | 'contentLanguage' | 'contentDisposition' | 'cacheControl' | 'etag' | 'lastModified' | 'metadata'>, size = held.contentLength ?? 0) => ({
    key,
    size,
    contentType: held.contentType,
    contentEncoding: held.contentEncoding,
    contentLanguage: held.contentLanguage,
    contentDisposition: held.contentDisposition,
    cacheControl: held.cacheControl,
    etag: held.etag,
    lastModified: held.lastModified,
    metadata: held.metadata,
});
const toUploadOptions = ({ metadata, ...attributes }: typeof ObjectInfo.Attributes.Type) => ({
    ...UndefinedOr.map(metadata, (held) => ({ metadata: { ...held } })),
    blobHTTPHeaders: Struct.renameKeys(attributes, { contentType: 'blobContentType', contentEncoding: 'blobContentEncoding', contentLanguage: 'blobContentLanguage', contentDisposition: 'blobContentDisposition', cacheControl: 'blobCacheControl' }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = ObjectStorage.driver(
    Effect.fnUntraced(function* (config: { readonly containerClient: ContainerClient } | { readonly container: string; readonly connectionString: Redacted.Redacted; readonly options?: StoragePipelineOptions }) {
        const containerClient =
            'containerClient' in config ? config.containerClient : yield* Effect.try({ try: () => BlobServiceClient.fromConnectionString(Redacted.value(config.connectionString), config.options).getContainerClient(config.container), catch: (cause) => ObjectStorageError.of(classify(cause), 'endpoint') });
        const blobClient = (key: string) => {
            encodeKeyPath(`${containerClient.containerName}/${key}`, { keys: 'verbatim' });
            return containerClient.getBlobClient(key);
        };
        const head = (key: string) =>
            Effect.map(
                request((options) => blobClient(key).getProperties(options)),
                (held) => describe(key, held),
            );
        const signedUrl = (key: string, permissions: string, expiresAt: DateTime.Utc, response: BlobGenerateSasUrlOptions = {}) => request(() => blobClient(key).generateSasUrl({ ...response, permissions: BlobSASPermissions.parse(permissions), expiresOn: DateTime.toDateUtc(expiresAt) }));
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
                    (held) => {
                        const partial = UndefinedOr.map(held.contentRange, resolveServedRange);
                        const stream = UndefinedOr.match(held.readableStreamBody, { onUndefined: () => Stream.empty, onDefined: (body) => fromReadable<Uint8Array, ReturnType<typeof classify>>({ evaluate: () => body, onError: classify }) });
                        return range === undefined || partial?.served !== undefined
                            ? Effect.succeed({ info: describe(key, held, partial?.totalSize), range: partial?.served, stream })
                            : Effect.failSync(() => {
                                  held.readableStreamBody?.destroy();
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
                        Stream.map((item) => (Predicate.isString(item) ? item : describe(item.name, { ...item.properties, etag: `"${item.properties.etag}"`, ...(item.metadata !== undefined && { metadata: item.metadata }) }))),
                    ),
            },
            put: Effect.fnUntraced(function* (key, stream, { attributes, partSize, concurrency, condition }) {
                const context = yield* Effect.context<never>();
                yield* request((options) =>
                    blobClient(key)
                        .getBlockBlobClient()
                        .uploadStream(Readable.fromWeb(Stream.toReadableStreamWith(stream, context, { signal: options.abortSignal })), partSize, concurrency, { ...options, ...toUploadOptions(attributes), conditions: condition }),
                );
                return yield* head(key);
            }),
            copy: Effect.fnUntraced(function* (sourceKey, destinationKey, { attributes = {}, condition }) {
                const { credential, url } = yield* Effect.try({ try: () => blobClient(sourceKey), catch: classify });
                const source = yield* credential instanceof StorageSharedKeyCredential
                    ? DateTime.now.pipe(
                          Effect.map(DateTime.add({ hours: 1 })),
                          Effect.flatMap((expiresAt) => signedUrl(sourceKey, 'r', expiresAt)),
                      )
                    : Effect.succeed(url);
                const token = yield* 'getToken' in credential ? request((options) => credential.getToken(StorageOAuthScopes, options)) : Effect.succeed(null);
                yield* request((options) =>
                    blobClient(destinationKey)
                        .getBlockBlobClient()
                        .syncUploadFromURL(source, { ...options, ...toUploadOptions(attributes), conditions: condition, ...(token !== null && { sourceAuthorization: { scheme: 'Bearer', value: token.token } }) }),
                );
            }),
            delete: { limit: 1, run: ([key]) => request((options) => blobClient(key).deleteIfExists(options)) },
            endpoint: Effect.sync(() => new URL(containerClient.url)),
            sign: {
                maxExpiry: Duration.infinity,
                run: Effect.fnUntraced(function* (target, { attributes, overwrite, expiresAt }) {
                    const { permissions, headers, response } = yield* PresignedUrl.Request.matchOrElse(
                        target,
                        {
                            GetObject: () => Effect.succeed({ permissions: 'r', headers: {}, response: Struct.omit(attributes, ['metadata']) }),
                            PutObject: () => Effect.succeed({ permissions: overwrite ? 'cw' : 'c', headers: { 'x-ms-blob-type': 'BlockBlob', ...ObjectInfo.headers(attributes, { attribute: 'x-ms-blob-', metadata: 'x-ms-meta-' }) }, response: {} }),
                            DeleteObject: () => Effect.succeed({ permissions: 'd', headers: {}, response: {} }),
                        },
                        () => Effect.fail({ _tag: 'Unsupported' as const }),
                    );
                    return { url: yield* signedUrl(target.key, permissions, expiresAt, response), headers };
                }),
            },
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
