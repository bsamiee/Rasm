import { Buffer } from 'node:buffer';
import { Readable } from 'node:stream';
import { BlobSASPermissions, BlobServiceClient, type ContainerClient, isRestError, StorageOAuthScopes, type StoragePipelineOptions, StorageSharedKeyCredential } from '@azure/storage-blob';
import { ByteSize, Config, DateTime, Duration, Effect, Match, Option, Redacted, Stream } from 'effect';
import { parseRetryAfterSeconds } from 'partial-content';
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPIRY = Duration.minutes(15);

// --- [OPERATIONS] ----------------------------------------------------------------------

const azureError =
    (operation: typeof StorageError.Operation.Type, key?: string) =>
    (cause: unknown): StorageError => {
        const rest = isRestError(cause) ? cause : undefined;
        const status = rest?.statusCode;
        const code = rest?.code ?? rest?.response?.headers.get('x-ms-error-code');
        const reason: typeof StorageError.Reason.Type = Match.value({ status, code }).pipe(
            Match.whenOr({ status: 404 }, { code: 'BlobNotFound' }, { code: 'ContainerNotFound' }, () => ({ _tag: 'NotFound' as const })),
            Match.whenOr({ status: 412 }, { code: 'ConditionNotMet' }, { code: 'BlobAlreadyExists' }, () => ({ _tag: 'PreconditionFailed' as const })),
            Match.whenOr({ status: 401 }, { status: 403 }, { code: 'AuthorizationFailure' }, { code: 'AuthorizationPermissionMismatch' }, () => ({ _tag: 'AccessDenied' as const })),
            Match.whenOr({ status: 429 }, { status: 503 }, { code: 'ServerBusy' }, { code: 'OperationTimedOut' }, () => ({
                _tag: 'Throttled' as const,
                retryAfter: Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(rest?.response?.headers.get('retry-after'), { allowHttpDate: true })), Duration.seconds),
            })),
            Match.orElse(() => ({ _tag: 'Unavailable' as const })),
        );
        return StorageError.of({ reason, operation, ...(key === undefined ? {} : { key }), cause });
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
): Option.Option.Value<Effect.Success<ReturnType<Backend['head']>>> => ({
    key,
    size: ByteSize.bytes(data.contentLength ?? 0),
    ...(data.contentType === undefined ? {} : { contentType: data.contentType }),
    ...(data.etag === undefined ? {} : { etag: data.etag }),
    ...(data.lastModified === undefined ? {} : { lastModified: DateTime.fromDateUnsafe(data.lastModified) }),
    ...(data.contentEncoding === undefined ? {} : { contentEncoding: data.contentEncoding }),
    ...(data.metadata === undefined ? {} : { metadata: data.metadata }),
});
const makeBackend: (config: AzureConfig) => Effect.Effect<Backend, StorageError> = Effect.fnUntraced(function* ({ connectionString, container, containerClient: existing, options: pipelineOptions }: AzureConfig) {
    const containerClient =
        existing ??
        (yield* connectionString === undefined
            ? StorageError.of({ reason: { _tag: 'Unsupported', detail: 'Azure provider requires containerClient or connectionString' }, operation: 'endpoint' })
            : Effect.try({
                  try: () => BlobServiceClient.fromConnectionString(Redacted.value(connectionString), pipelineOptions).getContainerClient(container),
                  catch: azureError('endpoint'),
              }));
    const head: Backend['head'] = (key) =>
        Effect.tryPromise({
            try: (abortSignal) => containerClient.getBlobClient(key).getProperties({ abortSignal }),
            catch: azureError('head', key),
        }).pipe(
            Effect.map((properties) => Option.some(blobInfo(key, properties))),
            Effect.catchReason('StorageError', 'NotFound', () => Effect.succeedNone),
        );
    const remove: Backend['delete'] = (key) =>
        Effect.tryPromise({
            try: (abortSignal) => containerClient.getBlobClient(key).deleteIfExists({ abortSignal }),
            catch: azureError('delete', key),
        }).pipe(Effect.asVoid);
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
        get: Effect.fnUntraced(function* (key, options = {}) {
            const { range } = options;
            if (range !== undefined && (!Number.isSafeInteger(range.start) || range.start < 0 || (range.end !== undefined && (!Number.isSafeInteger(range.end) || range.end < range.start)))) {
                return yield* StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'get', key });
            }
            const count = range?.end === undefined ? undefined : range.end - range.start + 1;
            const response = yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlobClient(key).download(range?.start, count, {
                        ...(options.ifMatch === undefined ? {} : { conditions: { ifMatch: options.ifMatch } }),
                        abortSignal,
                    }),
                catch: azureError('get', key),
            });
            const { readableStreamBody } = response;
            const stream =
                readableStreamBody === undefined
                    ? Stream.empty
                    : Stream.fromAsyncIterable(readableStreamBody, azureError('get', key)).pipe(
                          Stream.map((chunk) => (typeof chunk === 'string' ? Buffer.from(chunk) : chunk)),
                          Stream.ensuring(
                              Effect.sync(() => {
                                  readableStreamBody.destroy();
                              }),
                          ),
                      );
            return ObjectStorage.read(blobInfo(key, response), stream);
        }),
        put: Effect.fnUntraced(function* (key, body, options = {}) {
            const bytes = yield* ObjectStorage.toBytes(body);
            const uploaded = yield* Effect.tryPromise({
                try: (abortSignal) =>
                    containerClient.getBlockBlobClient(key).uploadData(bytes, {
                        blobHTTPHeaders: {
                            ...(options.contentType === undefined ? {} : { blobContentType: options.contentType }),
                            ...(options.contentEncoding === undefined ? {} : { blobContentEncoding: options.contentEncoding }),
                            ...(options.cacheControl === undefined ? {} : { blobCacheControl: options.cacheControl }),
                        },
                        ...(options.metadata === undefined ? {} : { metadata: { ...options.metadata } }),
                        ...(options.ifNoneMatch === undefined && options.ifMatch === undefined ? {} : { conditions: { ...(options.ifNoneMatch === undefined ? {} : { ifNoneMatch: options.ifNoneMatch }), ...(options.ifMatch === undefined ? {} : { ifMatch: options.ifMatch }) } }),
                        abortSignal,
                    }),
                catch: azureError('put', key),
            });
            return blobInfo(key, { contentLength: bytes.byteLength, contentType: options.contentType, etag: uploaded.etag, lastModified: uploaded.lastModified, contentEncoding: options.contentEncoding, metadata: options.metadata });
        }),
        delete: remove,
        deleteMany: (keys) => Effect.forEach(keys, remove, { concurrency: 16, discard: true }),
        copy: Effect.fnUntraced(function* (sourceKey, destinationKey, options = {}) {
            const sourceClient = containerClient.getBlobClient(sourceKey);
            const { credential } = sourceClient;
            const now = yield* DateTime.now;
            const sourceUrl =
                credential instanceof StorageSharedKeyCredential
                    ? yield* Effect.tryPromise({
                          try: () => sourceClient.generateSasUrl({ permissions: BlobSASPermissions.parse('r'), expiresOn: DateTime.addDuration(now, DEFAULT_EXPIRY).pipe(DateTime.toDateUtc) }),
                          catch: azureError('copy', sourceKey),
                      })
                    : sourceClient.url;
            const sourceAuthorization =
                typeof credential === 'object' && 'getToken' in credential
                    ? yield* Effect.tryPromise({
                          try: (abortSignal) => credential.getToken(StorageOAuthScopes, { abortSignal }),
                          catch: azureError('copy', sourceKey),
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
                catch: azureError('copy', destinationKey),
            });
            return Option.getOrElse(yield* head(destinationKey), () => blobInfo(destinationKey, { etag: copied.etag, lastModified: copied.lastModified, contentType: options.contentType, metadata: options.metadata }));
        }),
        list: (options = {}) => {
            const { delimiter, limit, prefix } = options;
            const pageOptions = limit === undefined ? {} : { maxPageSize: Math.min(Math.floor(limit), 5000) };
            const entries = Stream.unwrap(
                Effect.map(Effect.abortSignal, (abortSignal) => {
                    const listOptions = { abortSignal, includeMetadata: true, ...(prefix === undefined ? {} : { prefix }) };
                    return delimiter === undefined || delimiter.length === 0
                        ? Stream.fromAsyncIterable(containerClient.listBlobsFlat(listOptions).byPage(pageOptions), azureError('list', prefix)).pipe(Stream.map((page) => ({ prefixes: [], items: page.segment.blobItems })))
                        : Stream.fromAsyncIterable(containerClient.listBlobsByHierarchy(delimiter, listOptions).byPage(pageOptions), azureError('list', prefix)).pipe(Stream.map((page) => ({ prefixes: page.segment.blobPrefixes ?? [], items: page.segment.blobItems })));
                }),
            ).pipe(
                Stream.map(({ items, prefixes }): readonly ListEntry[] => [...prefixes.map((item): ListEntry => ({ _tag: 'Prefix', prefix: item.name })), ...items.map((item): ListEntry => ({ _tag: 'Object', info: blobInfo(item.name, { ...item.properties, metadata: item.metadata }) }))]),
                Stream.flattenIterable,
            );
            return limit === undefined ? entries : Stream.take(entries, limit);
        },
        sign: Effect.fnUntraced(function* (target, options = {}) {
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
                () => StorageError.of({ reason: { _tag: 'Unsupported', detail: `Azure SAS signing does not support ${target._tag}` }, operation: 'sign', key: target.key }),
            );
            const now = yield* DateTime.now;
            const expiresOn = DateTime.addDuration(now, options.expiresIn === undefined ? DEFAULT_EXPIRY : Duration.fromInputUnsafe(options.expiresIn)).pipe(DateTime.toDateUtc);
            const url = yield* Effect.tryPromise({
                try: () =>
                    containerClient.getBlobClient(target.key).generateSasUrl({
                        permissions: BlobSASPermissions.parse(request.permissions),
                        expiresOn,
                        ...request.sasOptions,
                    }),
                catch: (cause) => (cause instanceof RangeError ? StorageError.of({ reason: { _tag: 'Unsupported', detail: cause.message }, operation: 'sign', key: target.key, cause }) : azureError('sign', target.key)(cause)),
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
