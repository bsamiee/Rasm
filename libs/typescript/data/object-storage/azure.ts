import { Buffer } from 'node:buffer';
import { Readable } from 'node:stream';
import { BlobSASPermissions, BlobServiceClient, type ContainerClient, RestError, type StoragePipelineOptions } from '@azure/storage-blob';
import { ByteSize, Config, DateTime, Duration, Effect, Function, Option, Redacted, Stream } from 'effect';
import { parseRetryAfterSeconds } from 'partial-content';
import { type AzureBlobDownloadResponse, type AzureContainerClient, azureStore } from 'partial-content/azure';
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
type ObjectInfo = Option.Option.Value<Effect.Success<ReturnType<ObjectStorage['Service']['head']>>>;
type ListEntry = Stream.Success<ReturnType<ObjectStorage['Service']['list']>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPIRY = Duration.minutes(15);

// --- [OPERATIONS] ----------------------------------------------------------------------

const azureError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const status = cause instanceof RestError ? cause.statusCode : undefined;
        const code = cause instanceof RestError ? cause.code : undefined;
        if (status === 404 || code === 'BlobNotFound' || code === 'ContainerNotFound') {
            return StorageError.of({ reason: { _tag: 'NotFound' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (status === 412 || code === 'ConditionNotMet' || code === 'BlobAlreadyExists') {
            return StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (status === 401 || status === 403 || code === 'AuthorizationFailure' || code === 'AuthorizationPermissionMismatch') {
            return StorageError.of({ reason: { _tag: 'AccessDenied' }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        if (status === 429 || status === 503 || code === 'ServerBusy' || code === 'OperationTimedOut') {
            const rawRetry = cause instanceof RestError ? cause.response?.headers.get('retry-after') : undefined;
            const retryAfter = Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(rawRetry, { allowHttpDate: true })), Duration.seconds);
            return StorageError.of({ reason: { _tag: 'Throttled', retryAfter }, operation, ...(key === undefined ? {} : { key }), cause });
        }
        return StorageError.of({ reason: { _tag: 'Unavailable' }, operation, ...(key === undefined ? {} : { key }), cause });
    };
const blobInfo = (
    key: string,
    data: {
        readonly contentLength?: number | undefined;
        readonly contentType?: string | undefined;
        readonly etag?: string | undefined;
        readonly lastModified?: Date | undefined;
        readonly contentEncoding?: string | undefined;
        readonly metadata?: Readonly<Record<string, string>> | undefined;
    },
): ObjectInfo => ({
    key,
    size: ByteSize.bytes(data.contentLength ?? 0),
    ...(data.contentType === undefined ? {} : { contentType: data.contentType }),
    ...(data.etag === undefined ? {} : { etag: data.etag }),
    ...(data.lastModified === undefined ? {} : { lastModified: DateTime.fromDateUnsafe(data.lastModified) }),
    ...(data.contentEncoding === undefined ? {} : { contentEncoding: data.contentEncoding }),
    ...(data.metadata === undefined ? {} : { metadata: data.metadata }),
});
const toChunk = (chunk: string | Buffer): Uint8Array => (typeof chunk === 'string' ? Buffer.from(chunk) : chunk);
const azureAdapter = (containerClient: ContainerClient): AzureContainerClient => ({
    getBlobClient: (blobName) => {
        const client = containerClient.getBlobClient(blobName);
        return {
            getProperties: (options) =>
                client.getProperties(options).then((props) => ({
                    ...(props.contentLength === undefined ? {} : { contentLength: props.contentLength }),
                    ...(props.etag === undefined ? {} : { etag: props.etag }),
                    ...(props.lastModified === undefined ? {} : { lastModified: props.lastModified }),
                    ...(props.contentEncoding === undefined ? {} : { contentEncoding: props.contentEncoding }),
                })),
            download: (offset, count, options): Promise<AzureBlobDownloadResponse> =>
                client.download(offset, count, options).then((res) => ({
                    ...(res.readableStreamBody === undefined ? {} : { readableStreamBody: Readable.from(res.readableStreamBody) }),
                    ...(res.blobBody === undefined ? {} : { blobBody: res.blobBody }),
                    ...(res.contentLength === undefined ? {} : { contentLength: res.contentLength }),
                    ...(res.contentRange === undefined ? {} : { contentRange: res.contentRange }),
                    ...(res.etag === undefined ? {} : { etag: res.etag }),
                    ...(res.lastModified === undefined ? {} : { lastModified: res.lastModified }),
                    ...(res.contentEncoding === undefined ? {} : { contentEncoding: res.contentEncoding }),
                })),
            generateSasUrl: (options) =>
                client.generateSasUrl({
                    permissions: BlobSASPermissions.parse(options.permissions.toString()),
                    expiresOn: options.expiresOn,
                    ...(options.contentDisposition === undefined ? {} : { contentDisposition: options.contentDisposition }),
                    ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                    ...(options.cacheControl === undefined ? {} : { cacheControl: options.cacheControl }),
                }),
        };
    },
});
const resolveContainer = (config: AzureConfig): Effect.Effect<ContainerClient, StorageError> => {
    if (config.containerClient !== undefined) {
        return Effect.succeed(config.containerClient);
    }
    const { connectionString } = config;
    if (connectionString !== undefined) {
        return Effect.sync(() => BlobServiceClient.fromConnectionString(Redacted.value(connectionString), config.options).getContainerClient(config.container));
    }
    return StorageError.of({ reason: { _tag: 'Unsupported', detail: 'Azure provider requires containerClient or connectionString' }, operation: 'endpoint' });
};
const makeBackend: (config: AzureConfig) => Effect.Effect<Backend, StorageError> = Effect.fnUntraced(function* (config: AzureConfig) {
    const containerClient = yield* resolveContainer(config);
    const head: Backend['head'] = (key) =>
        Effect.tryPromise({
            try: (abortSignal) => containerClient.getBlobClient(key).getProperties({ abortSignal }),
            catch: azureError('head', key),
        }).pipe(
            Effect.map((properties) => Option.some(blobInfo(key, properties))),
            Effect.catchIf(({ reason }) => reason._tag === 'NotFound', Function.constant(Effect.succeedNone)),
        );
    const backend: Backend = {
        objects: azureStore({ containerClient: azureAdapter(containerClient), reservedPrefix: '' }),
        head,
        get: (key, options = {}) => {
            const offset = options.range?.start;
            const count = options.range?.end === undefined || offset === undefined ? undefined : options.range.end - offset + 1;
            return Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlobClient(key).download(offset, count, {
                        ...(options.ifMatch === undefined ? {} : { conditions: { ifMatch: options.ifMatch } }),
                        abortSignal,
                    }),
                catch: azureError('get', key),
            }).pipe(
                Effect.map((response) => {
                    const info = blobInfo(key, response);
                    const { readableStreamBody } = response;
                    const stream = readableStreamBody === undefined ? Stream.empty : Stream.fromAsyncIterable(readableStreamBody, azureError('get', key)).pipe(Stream.map(toChunk));
                    return ObjectStorage.read(info, stream);
                }),
            );
        },
        put: (key, body, options = {}) =>
            ObjectStorage.toBytes(body).pipe(
                Effect.flatMap((bytes) =>
                    Effect.tryPromise({
                        try: (abortSignal) =>
                            containerClient.getBlockBlobClient(key).uploadData(bytes, {
                                blobHTTPHeaders: {
                                    ...(options.contentType === undefined ? {} : { blobContentType: options.contentType }),
                                    ...(options.contentEncoding === undefined ? {} : { blobContentEncoding: options.contentEncoding }),
                                    ...(options.cacheControl === undefined ? {} : { blobCacheControl: options.cacheControl }),
                                },
                                ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                                ...(options.ifNoneMatch === undefined && options.ifMatch === undefined
                                    ? {}
                                    : { conditions: { ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }), ...(options.ifMatch === undefined ? {} : { ifMatch: options.ifMatch }) } }),
                                abortSignal,
                            }),
                        catch: azureError('put', key),
                    }).pipe(Effect.map((uploaded) => blobInfo(key, { contentLength: bytes.byteLength, contentType: options.contentType, etag: uploaded.etag, lastModified: uploaded.lastModified, contentEncoding: options.contentEncoding, metadata: options.metadata }))),
                ),
            ),
        delete: (key) =>
            Effect.tryPromise({
                try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }),
                catch: azureError('delete', key),
            }).pipe(Effect.asVoid),
        deleteMany: (keys) =>
            Effect.forEach(
                keys,
                (key) =>
                    Effect.tryPromise({
                        try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }),
                        catch: azureError('delete', key),
                    }),
                { concurrency: 16, discard: true },
            ),
        copy: (sourceKey, destinationKey, options = {}) =>
            Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlobClient(destinationKey).syncCopyFromURL(containerClient.getBlobClient(sourceKey).url, {
                        ...(options.ifNoneMatch === undefined ? {} : { conditions: { ifNoneMatch: options.ifNoneMatch } }),
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        abortSignal,
                    }),
                catch: azureError('copy', destinationKey),
            }).pipe(
                Effect.flatMap((copied) =>
                    head(destinationKey).pipe(
                        Effect.map(Option.getOrElse(() => blobInfo(destinationKey, { etag: copied.etag, lastModified: copied.lastModified, contentType: options.contentType }))),
                    ),
                ),
            ),
        list: (options = {}) => {
            const listOptions = options.prefix === undefined ? {} : { prefix: options.prefix };
            const entries: Stream.Stream<ListEntry, StorageError> =
                options.delimiter === undefined
                    ? Stream.fromAsyncIterable(containerClient.listBlobsFlat(listOptions), azureError('list', options.prefix)).pipe(
                          Stream.map((item) => ({ _tag: 'Object' as const, info: blobInfo(item.name, item.properties) })),
                      )
                    : Stream.fromAsyncIterable(containerClient.listBlobsByHierarchy(options.delimiter, listOptions), azureError('list', options.prefix)).pipe(
                          Stream.map((item): ListEntry => (item.kind === 'prefix' ? { _tag: 'Prefix', prefix: item.name } : { _tag: 'Object', info: blobInfo(item.name, item.properties) })),
                      );
            return options.limit === undefined ? entries : Stream.take(entries, options.limit);
        },
        sign: Effect.fnUntraced(function* (target, options = {}) {
            if (target._tag !== 'GetObject' && target._tag !== 'PutObject') {
                return yield* StorageError.of({ reason: { _tag: 'Unsupported', detail: `Azure SAS signing does not support ${target._tag}` }, operation: 'sign', key: target.key });
            }
            const now = yield* DateTime.now;
            const expiresOn = DateTime.addDuration(now, options.expiresIn === undefined ? DEFAULT_EXPIRY : Duration.fromInputUnsafe(options.expiresIn)).pipe(DateTime.toDateUtc);
            const permissions = BlobSASPermissions.parse(target._tag === 'GetObject' ? 'r' : 'cw');
            const headers: Record<string, string> = target._tag === 'PutObject' ? { 'x-ms-blob-type': 'BlockBlob', ...(options.contentType === undefined ? {} : { 'Content-Type': options.contentType }) } : {};
            const url = yield* Effect.tryPromise({
                try: () =>
                    containerClient.getBlobClient(target.key).generateSasUrl({
                        permissions,
                        expiresOn,
                        ...(options.contentType === undefined ? {} : { contentType: options.contentType }),
                    }),
                catch: azureError('sign', target.key),
            });
            return ObjectStorage.Signed.make({ url, headers });
        }),
    };
    return backend;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Azure = {
    layer: (config: AzureConfig) => ObjectStorage.layer(makeBackend(config)),
    layerConfig: (config: Config.Wrap<AzureConfig>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.flatMap(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Azure };
