import { Buffer } from 'node:buffer';
import { Readable } from 'node:stream';
import { BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { toReadable } from '@effect/platform-node/NodeStream';
import { ByteSize, Config, DateTime, Duration, Effect, Layer, Option, Predicate, type Record, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { type AzureBlobDownloadResponse, azureStore } from 'partial-content/azure';
import { StorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

type AzureConfig = { readonly containerClient: ContainerClient } | { readonly container: string; readonly connectionString: Redacted.Redacted<string>; readonly options?: StoragePipelineOptions };

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = StorageError.classify(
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
    },
    (cause) => (isRestError(cause) ? { status: cause.statusCode, code: cause.code ?? cause.response?.headers.get('x-ms-error-code'), headers: cause.response?.headers } : {}),
);
const blobInfo = (
    key: string,
    data: {
        readonly contentLength?: number | undefined;
        readonly contentType?: string | undefined;
        readonly etag?: string | undefined;
        readonly lastModified?: Date | undefined;
        readonly contentEncoding?: string | undefined;
        readonly metadata?: Record.ReadonlyRecord<string, string> | undefined;
    },
) => ({
    key,
    size: ByteSize.bytes(data.contentLength ?? 0),
    contentType: data.contentType,
    etag: data.etag,
    lastModified: Option.fromUndefinedOr(data.lastModified).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
    contentEncoding: data.contentEncoding,
    metadata: data.metadata,
});
const makeBackend = Effect.fnUntraced(function* (config: AzureConfig) {
    const containerClient = 'containerClient' in config ? config.containerClient : yield* Effect.try({ try: () => BlobServiceClient.fromConnectionString(Redacted.value(config.connectionString), config.options).getContainerClient(config.container), catch: fail('endpoint') });
    const head = (key: string) =>
        Effect.tryPromise({ try: (abortSignal: AbortSignal) => containerClient.getBlobClient(key).getProperties({ abortSignal }), catch: fail('head', key) }).pipe(
            Effect.map((properties) => Option.some(blobInfo(key, properties))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
    return yield* ObjectStorage.make({
        objects: azureStore({
            containerClient: {
                getBlobClient: (blobName) => {
                    const client = containerClient.getBlobClient(blobName);
                    return {
                        getProperties: (options) => client.getProperties(options),
                        download: (offset, count, options) =>
                            client.download(offset, count, options).then((response): AzureBlobDownloadResponse => ({
                                ...UndefinedOr.map(response.readableStreamBody, (body) => ({
                                    readableStreamBody: body instanceof Readable ? body : Readable.from(body),
                                })),
                                ...UndefinedOr.map(response.blobBody, (blobBody) => ({ blobBody })),
                                ...UndefinedOr.map(response.contentLength, (contentLength) => ({ contentLength })),
                                ...UndefinedOr.map(response.contentRange, (contentRange) => ({ contentRange })),
                                ...UndefinedOr.map(response.etag, (etag) => ({ etag })),
                                ...UndefinedOr.map(response.lastModified, (lastModified) => ({ lastModified })),
                                ...UndefinedOr.map(response.contentEncoding, (contentEncoding) => ({ contentEncoding })),
                            })),
                        generateSasUrl: (options) => client.generateSasUrl({ ...options, permissions: BlobSASPermissions.parse(options.permissions.toString()) }),
                    };
                },
            },
            reservedPrefix: '',
        }),
        head,
        get: (key, { range, ifMatch }) =>
            Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlobClient(key).download(
                        range?.start,
                        UndefinedOr.map(range?.end, (end) => end - (range?.start ?? 0) + 1),
                        { conditions: { ...UndefinedOr.map(ifMatch, (tag) => ({ ifMatch: tag })) }, abortSignal },
                    ),
                catch: fail('get', key),
            }).pipe(
                Effect.map((response) => ({
                    info: blobInfo(key, response),
                    stream: Option.match(Option.fromUndefinedOr(response.readableStreamBody), {
                        onNone: () => Stream.empty,
                        onSome: (body) =>
                            Stream.fromAsyncIterable(body, fail('get', key)).pipe(
                                Stream.map((chunk) => (Predicate.isString(chunk) ? Buffer.from(chunk) : chunk)),
                                Stream.ensuring(Effect.sync(() => body.destroy())),
                            ),
                    }),
                })),
            ),
        put: Effect.fnUntraced(function* (key, stream, options) {
            const readable = yield* toReadable(stream).pipe(Effect.acquireDisposable);
            yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlockBlobClient(key).uploadStream(readable, undefined, undefined, {
                        blobHTTPHeaders: {
                            ...UndefinedOr.map(options.contentType, (blobContentType) => ({ blobContentType })),
                            ...UndefinedOr.map(options.contentEncoding, (blobContentEncoding) => ({ blobContentEncoding })),
                            ...UndefinedOr.map(options.cacheControl, (blobCacheControl) => ({ blobCacheControl })),
                        },
                        metadata: { ...options.metadata },
                        conditions: { ...UndefinedOr.map(options.ifNoneMatch, (ifNoneMatch) => ({ ifNoneMatch })), ...UndefinedOr.map(options.ifMatch, (ifMatch) => ({ ifMatch })) },
                        abortSignal,
                    }),
                catch: fail('put', key),
            });
            return yield* head(key).pipe(Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'Unavailable' }, 'put', key))));
        }, Effect.scoped),
        delete: (key) => Effect.tryPromise({ try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }), catch: fail('delete', key) }),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
            const source = containerClient.getBlobClient(sourceKey);
            const { credential } = source;
            const sourceUrl =
                credential instanceof StorageSharedKeyCredential
                    ? yield* Effect.all([DateTime.now, ObjectStorage.signExpiry(sourceKey)]).pipe(
                          Effect.flatMap(([now, expiry]) => Effect.tryPromise({ try: () => source.generateSasUrl({ permissions: BlobSASPermissions.parse('r'), expiresOn: now.pipe(DateTime.addDuration(expiry), DateTime.toDateUtc) }), catch: fail('copy', sourceKey) })),
                      )
                    : source.url;
            const authorization =
                'getToken' in credential ? yield* Effect.tryPromise({ try: (abortSignal) => credential.getToken(StorageOAuthScopes, { abortSignal }), catch: fail('copy', sourceKey) }).pipe(Effect.map((token) => (token === null ? {} : { sourceAuthorization: { scheme: 'Bearer', value: token.token } }))) : {};
            yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlockBlobClient(destinationKey).syncUploadFromURL(sourceUrl, {
                        ...UndefinedOr.map(options.ifNoneMatch, (ifNoneMatch) => ({ conditions: { ifNoneMatch } })),
                        ...UndefinedOr.map(options.contentType, (blobContentType) => ({ blobHTTPHeaders: { blobContentType } })),
                        ...UndefinedOr.map(options.metadata, (metadata) => ({ metadata: { ...metadata } })),
                        ...authorization,
                        abortSignal,
                    }),
                catch: fail('copy', destinationKey),
            });
        }),
        list: ({ delimiter, limit, prefix }) =>
            Effect.abortSignal.pipe(
                Effect.map((abortSignal) => {
                    const listOptions = { abortSignal, includeMetadata: true, ...UndefinedOr.map(prefix, (start) => ({ prefix: start })) };
                    const pageOptions = { maxPageSize: Math.min(limit, 5000) };
                    return delimiter === undefined
                        ? Stream.fromAsyncIterable(containerClient.listBlobsFlat(listOptions).byPage(pageOptions), fail('list', prefix)).pipe(Stream.map((page) => page.segment.blobItems))
                        : Stream.fromAsyncIterable(containerClient.listBlobsByHierarchy(delimiter, listOptions).byPage(pageOptions), fail('list', prefix)).pipe(Stream.map((page) => [...(page.segment.blobPrefixes ?? []).map(Struct.get('name')), ...page.segment.blobItems]));
                }),
                Stream.unwrap,
                Stream.flattenIterable,
                Stream.map((item) => (Predicate.isString(item) ? item : blobInfo(item.name, { ...item.properties, metadata: item.metadata }))),
            ),
        sign: Effect.fnUntraced(function* (target, options) {
            const request = yield* ObjectStorage.Request.matchOrElse(
                target,
                {
                    GetObject: () => Effect.succeed({ permissions: 'r', headers: {}, sasOptions: { ...UndefinedOr.map(options.contentType, (contentType) => ({ contentType })) } }),
                    PutObject: () => Effect.succeed({ permissions: 'cw', headers: { 'x-ms-blob-type': 'BlockBlob', ...UndefinedOr.map(options.contentType, (contentType) => ({ 'Content-Type': contentType })) }, sasOptions: {} }),
                },
                () => StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
            );
            const [now, duration] = yield* Effect.all([DateTime.now, ObjectStorage.signExpiry(target.key, options.expiresIn, Duration.infinity)]);
            const url = yield* Effect.tryPromise({
                try: () => containerClient.getBlobClient(target.key).generateSasUrl({ permissions: BlobSASPermissions.parse(request.permissions), expiresOn: now.pipe(DateTime.addDuration(duration), DateTime.toDateUtc), ...request.sasOptions }),
                catch: (cause) => (cause instanceof RangeError ? StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(cause) : fail('sign', target.key)(cause)),
            });
            return ObjectStorage.Signed.make({ url, headers: request.headers });
        }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = {
    layer: (config: AzureConfig) => Layer.effect(ObjectStorage, makeBackend(config)),
    layerConfig: (config: Config.Wrap<AzureConfig>) => Config.unwrap(config).pipe(Effect.flatMap(makeBackend), Layer.effect(ObjectStorage)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
