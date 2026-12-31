import { once } from 'node:events';
import { fromWritable } from '@effect/platform-node/NodeSink';
import { type File, type FileMetadata, GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
import { DateTime, Duration, Effect, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import type { Provider } from '#/provider';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

const ListResponse = Schema.Struct({ data: Schema.Struct({ prefixes: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), nextPageToken: Schema.optionalKey(Schema.NonEmptyString) }) });
const RewriteResponse = Schema.Struct({ data: Schema.Struct({ resource: Schema.Struct({ ...Struct.Record(['etag', 'updated'], Schema.String), size: Schema.Union([Schema.String, Schema.Finite]) }) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeList = Schema.decodeUnknownEffect(ListResponse);
const decodeRewrite = Schema.decodeUnknownEffect(RewriteResponse);

const classify = ObjectStorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gcs = ObjectStorage.driver(({ storage: client, options, digestMetadataKey, ...config }: { readonly bucket: string; readonly storage?: Storage; readonly options?: StorageOptions; readonly digestMetadataKey?: string }) =>
    Effect.sync(() => {
        const storage = client ?? new Storage(options);
        const bucket = storage.bucket(config.bucket);

        const toObjectInfo = (key: string, { size = 0, updated, metadata, ...stored }: FileMetadata) => {
            const custom = UndefinedOr.map(metadata, Record.filter(Predicate.isString));
            return { ...stored, key, size: Number(size), lastModified: updated, metadata: custom, digest: UndefinedOr.map(digestMetadataKey, (name) => custom?.[name]) };
        };

        const stat = (key: string) =>
            Effect.map(
                classify.request(() => bucket.file(key).getMetadata()),
                ([metadata]) => metadata,
            );

        const read = Effect.fnUntraced(function* (key: string, conditions: Parameters<Provider['get']>[1], missingGeneration?: FileMetadata['generation']): Effect.fn.Return<Effect.Success<ReturnType<Provider['get']>>, Effect.Error<ReturnType<Provider['get']>>> {
            const metadata = yield* stat(key);
            const info = toObjectInfo(key, metadata);
            const range = yield* ObjectInfo.resolveRange(info, conditions);
            const body = bucket.file(key, Struct.pick(metadata, ['generation'])).createReadStream({ decompress: false, ...range });
            return yield* classify
                .request(({ abortSignal }) => once(body, 'readable', { signal: abortSignal }))
                .pipe(
                    Effect.onInterrupt(() => Effect.sync(() => body.destroy())),
                    Effect.as({ info, range, stream: Stream.fromAsyncIterable<Uint8Array, ReturnType<typeof classify>>(body, classify) }),
                    Effect.catchIf(
                        ({ _tag }) => _tag === 'NotFound' && metadata.generation !== missingGeneration,
                        () => read(key, conditions, metadata.generation),
                    ),
                );
        });

        return {
            isKey: (key) => key !== '.' && key !== '..',
            head: (key) => Effect.map(stat(key), (metadata) => toObjectInfo(key, metadata)),
            get: read,

            list: {
                limit: 1000,
                entries: (scope, pageSize) =>
                    Stream.paginate(
                        undefined,
                        Effect.fnUntraced(function* (pageToken: string | undefined) {
                            const [files, , response] = yield* classify.request(() => bucket.getFiles({ ...scope, autoPaginate: false, maxResults: pageSize, ...(pageToken !== undefined && { pageToken }) }));
                            const { data } = yield* Effect.mapError(decodeList(response), classify);
                            return [[...files.map(({ name, metadata }) => toObjectInfo(name, metadata)), ...data.prefixes], Option.fromUndefinedOr(data.nextPageToken)] as const;
                        }),
                    ),
            },

            put: Effect.fnUntraced(function* (key, stream, { attributes, size = Number.POSITIVE_INFINITY, partSize, condition }) {
                const file = bucket.file(key);
                const stored = yield* condition.ifMatch === undefined ? Effect.undefined : Effect.tap(stat(key), (metadata) => ObjectInfo.checkPreconditions(Effect.succeed(metadata), condition));
                yield* Stream.run(
                    stream,
                    fromWritable({
                        evaluate: () =>
                            file.createWriteStream({
                                resumable: size > partSize,
                                metadata: attributes,
                                preconditionOpts: stored === undefined ? { ...(condition.ifNoneMatch !== undefined && { ifGenerationMatch: 0 }) } : Struct.renameKeys(Struct.pick(stored, ['generation', 'metageneration']), { generation: 'ifGenerationMatch', metageneration: 'ifMetagenerationMatch' }),
                            }),
                        onError: classify,
                    }),
                );
                return toObjectInfo(key, file.metadata);
            }),

            copy: Effect.fnUntraced(function* (source, key, { attributes, replaces, condition }) {
                const stored = yield* Effect.tap(stat(source.key), (metadata) => ObjectInfo.checkPreconditions(Effect.succeed(metadata), { ifMatch: source.etag }));
                const [, response] = yield* classify.request(() => bucket.file(source.key, Struct.pick(stored, ['generation'])).copy(bucket.file(key), { ...(replaces && attributes), ...(condition.ifNoneMatch !== undefined && { preconditionOpts: { ifGenerationMatch: 0 } }) }));
                const { data } = yield* Effect.mapError(decodeRewrite(response), classify);
                return toObjectInfo(key, { ...attributes, ...data.resource });
            }),

            delete: { limit: 1, run: ([key]) => classify.request(() => bucket.file(key).delete({ ignoreNotFound: true })) },
            endpoint: Effect.sync(() => new URL(`${storage.apiEndpoint}/${config.bucket}`)),

            sign: PresignedUrl.signObjects(Duration.days(7), (key, { attributes, size, overwrite, signedAt, expiresAt }) => {
                const issue = (action: Parameters<File['getSignedUrl']>[0]['action'], headers: Record.ReadonlyRecord<string, string> = {}, queryParams: Record.ReadonlyRecord<string, string> = {}, contentLength?: number) =>
                    Effect.map(
                        classify.request(() => bucket.file(key).getSignedUrl({ version: 'v4', action, queryParams, extensionHeaders: { ...headers, ...(contentLength !== undefined && { 'content-length': `${contentLength}` }) }, accessibleAt: DateTime.toDateUtc(signedAt), expires: DateTime.toDateUtc(expiresAt) })),
                        ([url]) => ({ url, headers }),
                    );

                return {
                    GetObject: () => issue('read', {}, ObjectInfo.responseHeaders(attributes)),
                    PutObject: () => issue('write', { ...ObjectInfo.headers(attributes, { attribute: '', metadata: 'x-goog-meta-' }), ...(!overwrite && { 'x-goog-if-generation-match': '0' }) }, {}, size),
                    DeleteObject: () => issue('delete'),
                };
            }),
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gcs };
