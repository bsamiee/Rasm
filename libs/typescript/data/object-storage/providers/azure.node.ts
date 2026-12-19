import { Readable } from 'node:stream';
import { type BlobGetPropertiesResponse, BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { ByteSize, DateTime, Duration, Effect, Option, Predicate, Redacted, Stream, Struct, UndefinedOr } from 'effect';
import { type AzureBlobDownloadResponse, azureStore } from 'partial-content/azure';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';
import { Provider } from '#/providers/provider';
import { ObjectStorage } from '#/storage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const encoder = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify(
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
const blobInfo = (key: string, data: Pick<BlobGetPropertiesResponse, 'contentLength' | 'contentType' | 'etag' | 'lastModified' | 'contentEncoding' | 'metadata'>) => ({
    key,
    size: ByteSize.bytes(data.contentLength ?? 0),
    contentType: data.contentType,
    etag: data.etag,
    lastModified: Option.fromUndefinedOr(data.lastModified).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
    contentEncoding: data.contentEncoding,
    metadata: data.metadata,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = Provider.layers(
    Effect.fnUntraced(function* (config: { readonly containerClient: ContainerClient } | { readonly container: string; readonly connectionString: Redacted.Redacted<string>; readonly options?: StoragePipelineOptions }) {
        const containerClient = 'containerClient' in config ? config.containerClient : yield* Effect.try({ try: () => BlobServiceClient.fromConnectionString(Redacted.value(config.connectionString), config.options).getContainerClient(config.container), catch: fail('endpoint') });
        const head = (key: string) => Provider.ifFound(Effect.tryPromise({ try: (abortSignal) => containerClient.getBlobClient(key).getProperties({ abortSignal }), catch: fail('head', key) }), (properties) => blobInfo(key, properties));
        return yield* ObjectStorage.make({
            objects: azureStore({
                containerClient: {
                    getBlobClient: (blobName) => {
                        const client = containerClient.getBlobClient(blobName);
                        return {
                            getProperties: (options) => client.getProperties(options),
                            download: (offset, count, options) =>
                                client
                                    .download(offset, count, options)
                                    .then(({ readableStreamBody, blobBody, contentLength, contentRange, etag, lastModified, contentEncoding }): AzureBlobDownloadResponse => ({
                                        ...(readableStreamBody !== undefined && { readableStreamBody: readableStreamBody instanceof Readable ? readableStreamBody : Readable.from(readableStreamBody) }),
                                        ...(blobBody !== undefined && { blobBody }),
                                        ...(contentLength !== undefined && { contentLength }),
                                        ...(contentRange !== undefined && { contentRange }),
                                        ...(etag !== undefined && { etag }),
                                        ...(lastModified !== undefined && { lastModified }),
                                        ...(contentEncoding !== undefined && { contentEncoding }),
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
                    Effect.filterOrFail(
                        (response) => range === undefined || response.contentLength !== 0,
                        ({ readableStreamBody }) => {
                            readableStreamBody?.destroy();
                            return ObjectStorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', key)();
                        },
                    ),
                    Effect.map((response) => ({
                        info: blobInfo(key, response),
                        stream: UndefinedOr.match(response.readableStreamBody, {
                            onUndefined: () => Stream.empty,
                            onDefined: (body) =>
                                Stream.fromAsyncIterable(body, fail('get', key)).pipe(
                                    Stream.map((chunk) => (Predicate.isString(chunk) ? encoder.encode(chunk) : chunk)),
                                    Stream.ensuring(Effect.sync(() => body.destroy())),
                                ),
                        }),
                    })),
                ),
            put: Effect.fnUntraced(function* (key, stream, options) {
                const context = yield* Effect.context<never>();
                yield* Effect.tryPromise({
                    try: (abortSignal) =>
                        containerClient
                            .getBlockBlobClient(key)
                            .uploadStream(Readable.fromWeb(Stream.toReadableStreamWith(stream, context, { signal: abortSignal })), undefined, undefined, {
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
                return yield* head(key).pipe(Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', key))));
            }),
            delete: (key) => Effect.tryPromise({ try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }), catch: fail('delete', key) }),
            copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
                const source = containerClient.getBlobClient(sourceKey);
                const { credential } = source;
                const sourceUrl =
                    credential instanceof StorageSharedKeyCredential
                        ? yield* Effect.all([DateTime.now, Provider.signExpiry(sourceKey)]).pipe(
                              Effect.flatMap(([now, expiry]) => Effect.tryPromise({ try: () => source.generateSasUrl({ permissions: BlobSASPermissions.parse('r'), expiresOn: now.pipe(DateTime.addDuration(expiry), DateTime.toDateUtc) }), catch: fail('copy', sourceKey) })),
                          )
                        : source.url;
                const authorization =
                    'getToken' in credential ? yield* Effect.tryPromise({ try: (abortSignal) => credential.getToken(StorageOAuthScopes, { abortSignal }), catch: fail('copy', sourceKey) }).pipe(Effect.map((token) => (token === null ? {} : { sourceAuthorization: { scheme: 'Bearer', value: token.token } }))) : {};
                yield* Effect.tryPromise({
                    try: (abortSignal) =>
                        containerClient
                            .getBlockBlobClient(destinationKey)
                            .syncUploadFromURL(sourceUrl, {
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
                    Stream.map((item) => (Predicate.isString(item) ? item : blobInfo(item.name, { ...item, ...item.properties }))),
                ),
            sign: Effect.fnUntraced(function* (target, options) {
                const request = yield* Presigned.Request.matchOrElse(
                    target,
                    {
                        GetObject: () => Effect.succeed({ permissions: 'r', headers: {}, sasOptions: { ...UndefinedOr.map(options.contentType, (contentType) => ({ contentType })) } }),
                        PutObject: () => Effect.succeed({ permissions: 'cw', headers: { 'x-ms-blob-type': 'BlockBlob', ...UndefinedOr.map(options.contentType, (contentType) => ({ 'Content-Type': contentType })) }, sasOptions: {} }),
                    },
                    () => ObjectStorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
                );
                const [now, duration] = yield* Effect.all([DateTime.now, Provider.signExpiry(target.key, options.expiresIn, Duration.infinity)]);
                const url = yield* Effect.tryPromise({
                    try: () => containerClient.getBlobClient(target.key).generateSasUrl({ permissions: BlobSASPermissions.parse(request.permissions), expiresOn: now.pipe(DateTime.addDuration(duration), DateTime.toDateUtc), ...request.sasOptions }),
                    catch: (cause) => (cause instanceof RangeError ? ObjectStorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(cause) : fail('sign', target.key)(cause)),
                });
                return Presigned.make({ url, headers: request.headers });
            }),
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
