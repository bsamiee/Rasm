import { Readable } from 'node:stream';
import { type BlobClient, type BlobGenerateSasUrlOptions, type BlobGetPropertiesResponse, BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { fromReadable } from '@effect/platform-node/NodeStream';
import { DateTime, Duration, Effect, Predicate, Record, Redacted, Stream, String, Struct, UndefinedOr } from 'effect';
import { resolveServedRange } from 'partial-content';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const uploadNames = Record.map(Struct.omit(ObjectInfo.Attributes.fields, ['metadata']), (_, name) => `blob${String.capitalize(name)}` as const);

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

const toObjectInfo = (key: string, blob: Pick<BlobGetPropertiesResponse, keyof typeof ObjectInfo.Attributes.fields | 'contentLength' | 'etag' | 'lastModified'>, size = blob.contentLength ?? 0) => {
    const { etag, lastModified, metadata } = blob;
    return { ...Record.map(uploadNames, (_, name) => blob[name]), key, size, etag, lastModified, metadata };
};

const toUploadOptions = ({ metadata, ...attributes }: typeof ObjectInfo.Attributes.Type) => ({ ...UndefinedOr.map(metadata, (properties) => ({ metadata: { ...properties } })), blobHTTPHeaders: Struct.renameKeys(attributes, uploadNames) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = ObjectStorage.driver(
    Effect.fnUntraced(function* (config: { readonly containerClient: ContainerClient } | { readonly container: string; readonly connectionString: Redacted.Redacted; readonly options?: StoragePipelineOptions }) {
        const containerClient =
            'containerClient' in config ? config.containerClient : yield* Effect.try({ try: () => BlobServiceClient.fromConnectionString(Redacted.value(config.connectionString), config.options).getContainerClient(config.container), catch: ObjectStorageError.from({ _tag: 'Unavailable' }, 'endpoint') });
        const blobClient = (key: string) => containerClient.getBlobClient(key);
        const signedUrl = (client: BlobClient, permissions: string, expiresAt: DateTime.Utc, response: BlobGenerateSasUrlOptions = {}) => classify.request(() => client.generateSasUrl({ ...response, permissions: BlobSASPermissions.parse(permissions), expiresOn: DateTime.toDateUtc(expiresAt) }));

        return {
            head: (key) =>
                Effect.map(
                    classify.request((options) => blobClient(key).getProperties(options)),
                    (properties) => toObjectInfo(key, properties),
                ),

            get: (key, { range, ifMatch }) =>
                Effect.flatMap(
                    classify.request((options) =>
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
                limit: 5000,
                entries: ({ prefix, delimiter }, maxPageSize) => {
                    const options = (abortSignal: AbortSignal) => ({ abortSignal, includeMetadata: true, ...(prefix !== undefined && { prefix }) });
                    const pages =
                        delimiter === undefined
                            ? classify.pages((signal) => containerClient.listBlobsFlat(options(signal)).byPage({ maxPageSize })).pipe(Stream.map(({ segment }) => segment.blobItems))
                            : classify.pages((signal) => containerClient.listBlobsByHierarchy(delimiter, options(signal)).byPage({ maxPageSize })).pipe(Stream.map(({ segment }) => [...(segment.blobPrefixes ?? []).map(Struct.get('name')), ...segment.blobItems]));
                    return Stream.map(Stream.flattenIterable(pages), (item) => (Predicate.isString(item) ? item : toObjectInfo(item.name, { ...item.properties, etag: `"${item.properties.etag}"`, ...(item.metadata !== undefined && { metadata: item.metadata }) })));
                },
            },

            put: Effect.fnUntraced(function* (key, stream, { attributes, size, partSize, concurrency, condition }) {
                const context = yield* Effect.context<never>();
                const client = containerClient.getBlockBlobClient(key);
                const uploadOptions = { ...toUploadOptions(attributes), conditions: condition };
                const { etag, lastModified } = yield* size !== undefined && size <= partSize
                    ? Effect.flatMap(Stream.mkUint8Array(stream), (body) => classify.request((options) => client.upload(body, body.byteLength, { ...options, ...uploadOptions })))
                    : classify.request((options) => client.uploadStream(Readable.fromWeb(Stream.toReadableStreamWith(stream, context, { signal: options.abortSignal })), partSize, concurrency, { ...options, ...uploadOptions }));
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
                const token = yield* 'getToken' in credential ? classify.request((options) => credential.getToken(StorageOAuthScopes, options)) : Effect.succeed(null);
                const { etag, lastModified } = yield* classify.request((options) =>
                    containerClient
                        .getBlockBlobClient(key)
                        .syncUploadFromURL(readable, { ...options, ...toUploadOptions(replaces ? attributes : {}), conditions: condition, sourceConditions: { ...(source.etag !== undefined && { ifMatch: source.etag }) }, ...(token !== null && { sourceAuthorization: { scheme: 'Bearer', value: token.token } }) }),
                );
                return { ...attributes, etag, lastModified };
            }),

            delete: { limit: 1, run: ([key]) => classify.request((options) => blobClient(key).deleteIfExists(options)) },
            endpoint: Effect.sync(() => new URL(containerClient.url)),

            sign: PresignedUrl.signObjects(Duration.infinity, (key, { attributes, size, overwrite, expiresAt }) => {
                const issue = (permissions: string, headers: Record.ReadonlyRecord<string, string> = {}, response?: BlobGenerateSasUrlOptions) => Effect.map(signedUrl(blobClient(key), permissions, expiresAt, response), (url) => ({ url, headers }));
                return {
                    GetObject: () => issue('r', {}, Struct.omit(attributes, ['metadata'])),
                    PutObject: () =>
                        size === undefined ? issue(overwrite ? 'cw' : 'c', { 'x-ms-blob-type': 'BlockBlob', ...ObjectInfo.headers(attributes, { attribute: 'x-ms-blob-', metadata: 'x-ms-meta-' }) }) : Effect.fail({ _tag: 'Unsupported' as const, detail: 'no signed URL of Azure limits a size, so leave size out' }),
                    DeleteObject: () => issue('d'),
                };
            }),
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
