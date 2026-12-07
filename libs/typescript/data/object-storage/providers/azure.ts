import { Buffer } from 'node:buffer';
import { Readable } from 'node:stream';
import { BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { ByteSize, Config, DateTime, Duration, Effect, Option, Predicate, type Record, Redacted, Stream, UndefinedOr } from 'effect';
import { type AzureBlobDownloadResponse, azureStore } from 'partial-content/azure';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface AzureConfig {
    readonly container: string;
    readonly containerClient?: ContainerClient;
    readonly connectionString?: Redacted.Redacted<string>;
    readonly options?: StoragePipelineOptions;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;
type ListEntry = Stream.Success<ReturnType<Backend['list']>>;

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
const makeBackend: (config: AzureConfig) => Effect.Effect<Backend, StorageError> = Effect.fnUntraced(function* ({ connectionString, container, containerClient: existing, options: pipelineOptions }: AzureConfig) {
    const containerClient =
        existing ??
        (yield* connectionString === undefined
            ? StorageError.of({ _tag: 'Unsupported' }, 'endpoint')()
            : Effect.try({
                  try: () => BlobServiceClient.fromConnectionString(Redacted.value(connectionString), pipelineOptions).getContainerClient(container),
                  catch: fail('endpoint'),
              }));
    const head: Backend['head'] = (key) =>
        Effect.tryPromise({
            try: (abortSignal) => containerClient.getBlobClient(key).getProperties({ abortSignal }),
            catch: fail('head', key),
        }).pipe(
            Effect.map((properties) => Option.some(blobInfo(key, properties))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
    return {
        objects: azureStore({
            containerClient: {
                getBlobClient: (blobName) => {
                    const client = containerClient.getBlobClient(blobName);
                    return {
                        getProperties: (options) => client.getProperties(options),
                        download: (offset, count, options) =>
                            client.download(offset, count, options).then((res): AzureBlobDownloadResponse => {
                                const { readableStreamBody } = res;
                                const body =
                                    readableStreamBody === undefined || readableStreamBody instanceof Readable
                                        ? readableStreamBody
                                        : Readable.from(readableStreamBody).once('close', () => {
                                              readableStreamBody.destroy();
                                          });
                                return {
                                    ...(body === undefined ? {} : { readableStreamBody: body }),
                                    ...(res.blobBody === undefined ? {} : { blobBody: res.blobBody }),
                                    ...(res.contentLength === undefined ? {} : { contentLength: res.contentLength }),
                                    ...(res.contentRange === undefined ? {} : { contentRange: res.contentRange }),
                                    ...(res.etag === undefined ? {} : { etag: res.etag }),
                                    ...(res.lastModified === undefined ? {} : { lastModified: res.lastModified }),
                                    ...(res.contentEncoding === undefined ? {} : { contentEncoding: res.contentEncoding }),
                                };
                            }),
                        generateSasUrl: (options) => client.generateSasUrl({ ...options, permissions: BlobSASPermissions.parse(options.permissions.toString()) }),
                    };
                },
            },
            reservedPrefix: '',
        }),
        head,
        get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
            const response = yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlobClient(key).download(
                        range?.start,
                        UndefinedOr.map(range?.end, (end) => end - (range?.start ?? 0) + 1),
                        { conditions: ifMatch === undefined ? {} : { ifMatch }, abortSignal },
                    ),
                catch: fail('get', key),
            });
            const { readableStreamBody } = response;
            return {
                info: blobInfo(key, response),
                stream: Option.match(Option.fromUndefinedOr(readableStreamBody), {
                    onNone: () => Stream.empty,
                    onSome: (body) =>
                        Stream.fromAsyncIterable(body, fail('get', key)).pipe(
                            Stream.map((chunk) => (Predicate.isString(chunk) ? Buffer.from(chunk) : chunk)),
                            Stream.ensuring(Effect.sync(() => body.destroy())),
                        ),
                }),
            };
        }),
        put: (key, bytes, options) =>
            Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlockBlobClient(key).uploadData(bytes, {
                        blobHTTPHeaders: {
                            ...(options.contentType === undefined ? {} : { blobContentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { blobContentEncoding: options.contentEncoding }),
                            ...(options.cacheControl === undefined ? {} : { blobCacheControl: options.cacheControl }),
                        },
                        metadata: { ...options.metadata },
                        conditions: { ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }), ...(options.ifMatch === undefined ? {} : { ifMatch: options.ifMatch }) },
                        abortSignal,
                    }),
                catch: fail('put', key),
            }).pipe(Effect.map((uploaded) => blobInfo(key, { contentLength: bytes.byteLength, contentType: options.contentType, etag: uploaded.etag, lastModified: uploaded.lastModified, contentEncoding: options.contentEncoding, metadata: options.metadata }))),
        delete: (key) =>
            Effect.tryPromise({
                try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }),
                catch: fail('delete', key),
            }).pipe(Effect.asVoid),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options) {
            const sourceClient = containerClient.getBlobClient(sourceKey);
            const { credential } = sourceClient;
            const now = yield* DateTime.now;
            const sourceUrl =
                credential instanceof StorageSharedKeyCredential
                    ? yield* Effect.flatMap(ObjectStorage.signExpiry(sourceKey), (expiry) =>
                          Effect.tryPromise({
                              try: () => sourceClient.generateSasUrl({ permissions: BlobSASPermissions.parse('r'), expiresOn: DateTime.addDuration(now, expiry).pipe(DateTime.toDateUtc) }),
                              catch: fail('copy', sourceKey),
                          }),
                      )
                    : sourceClient.url;
            const sourceAuthorization =
                'getToken' in credential
                    ? yield* Effect.tryPromise({
                          try: (abortSignal) => credential.getToken(StorageOAuthScopes, { abortSignal }),
                          catch: fail('copy', sourceKey),
                      }).pipe(Effect.map((token) => (token === null ? undefined : { scheme: 'Bearer', value: token.token })))
                    : undefined;
            const copied = yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlockBlobClient(destinationKey).syncUploadFromURL(sourceUrl, {
                        ...(options.ifNoneMatch === undefined ? {} : { conditions: { ifNoneMatch: options.ifNoneMatch } }),
                        ...(options.contentType === undefined ? {} : { blobHTTPHeaders: { blobContentType: options.contentType } }),
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        ...(sourceAuthorization === undefined ? {} : { sourceAuthorization }),
                        abortSignal,
                    }),
                catch: fail('copy', destinationKey),
            });
            return Option.getOrElse(yield* head(destinationKey), () => blobInfo(destinationKey, { etag: copied.etag, lastModified: copied.lastModified, contentType: options.contentType, metadata: options.metadata }));
        }),
        list: ({ delimiter, limit, prefix }) => {
            const pageOptions = { maxPageSize: Math.min(limit, 5000) };
            return Effect.abortSignal.pipe(
                Effect.map((abortSignal) => {
                    const listOptions = { abortSignal, includeMetadata: true, ...(prefix === undefined ? {} : { prefix }) };
                    return delimiter === undefined
                        ? Stream.fromAsyncIterable(containerClient.listBlobsFlat(listOptions).byPage(pageOptions), fail('list', prefix)).pipe(Stream.map((page) => ({ prefixes: [], items: page.segment.blobItems })))
                        : Stream.fromAsyncIterable(containerClient.listBlobsByHierarchy(delimiter, listOptions).byPage(pageOptions), fail('list', prefix)).pipe(Stream.map((page) => ({ prefixes: page.segment.blobPrefixes ?? [], items: page.segment.blobItems })));
                }),
                Stream.unwrap,
                Stream.map(({ items, prefixes }): readonly ListEntry[] => [...prefixes.map((item): ListEntry => ({ _tag: 'Prefix', prefix: item.name })), ...items.map((item): ListEntry => ({ _tag: 'Object', info: blobInfo(item.name, { ...item.properties, metadata: item.metadata }) }))]),
                Stream.flattenIterable,
            );
        },
        sign: Effect.fnUntraced(function* (target, options) {
            const request = yield* ObjectStorage.Request.matchOrElse(
                target,
                {
                    GetObject: () =>
                        Effect.succeed({
                            permissions: 'r',
                            headers: {},
                            sasOptions: options.contentType === undefined ? {} : { contentType: options.contentType },
                        }),
                    PutObject: () =>
                        Effect.succeed({
                            permissions: 'cw',
                            headers: { 'x-ms-blob-type': 'BlockBlob', ...(options.contentType === undefined ? {} : { 'Content-Type': options.contentType }) },
                            sasOptions: {},
                        }),
                },
                () => StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
            );
            const [now, duration] = yield* Effect.all([DateTime.now, ObjectStorage.signExpiry(target.key, options.expiresIn, Duration.infinity)]);
            const expiresOn = DateTime.addDuration(now, duration).pipe(DateTime.toDateUtc);
            const url = yield* Effect.tryPromise({
                try: () =>
                    containerClient.getBlobClient(target.key).generateSasUrl({
                        permissions: BlobSASPermissions.parse(request.permissions),
                        expiresOn,
                        ...request.sasOptions,
                    }),
                catch: (cause) => (cause instanceof RangeError ? StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(cause) : fail('sign', target.key)(cause)),
            });
            return ObjectStorage.Signed.make({ url, headers: request.headers });
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = {
    layer: (config: AzureConfig) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<AzureConfig>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
