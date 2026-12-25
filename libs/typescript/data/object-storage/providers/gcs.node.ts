import { once } from 'node:events';
import { fromWritable } from '@effect/platform-node/NodeSink';
import { type File, type FileMetadata, GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
import { DateTime, Duration, Effect, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import type { Provider } from '#/provider';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_RESULTS = 1000;

// --- [TYPES] ---------------------------------------------------------------------------

const ListResponse = Schema.Struct({ data: Schema.Struct({ prefixes: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), nextPageToken: Schema.optionalKey(Schema.NonEmptyString) }) });
const RewriteResponse = Schema.Struct({ data: Schema.Struct({ resource: Schema.Struct({ ...Struct.Record(['etag', 'updated'], Schema.String), size: Schema.Union([Schema.String, Schema.Finite]) }) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeList = Schema.decodeUnknownEffect(ListResponse);
const decodeRewrite = Schema.decodeUnknownEffect(RewriteResponse);
const classify = ObjectStorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));
const request = <A>(run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: classify });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gcs = ObjectStorage.driver(({ storage: opened, options, digestMetadataKey, ...config }: { readonly bucket: string; readonly storage?: Storage; readonly options?: StorageOptions; readonly digestMetadataKey?: string }) =>
    Effect.sync(() => {
        const storage = opened ?? new Storage(options);
        const bucket = storage.bucket(config.bucket);
        const toObjectInfo = (key: string, { size = 0, updated, metadata, ...stored }: FileMetadata) => {
            const custom = UndefinedOr.map(metadata, Record.filter(Predicate.isString));
            return { ...stored, key, size: Number(size), lastModified: updated, metadata: custom, digest: UndefinedOr.map(digestMetadataKey, (name) => custom?.[name]) };
        };
        const stat = (key: string) =>
            Effect.map(
                request(() => bucket.file(key).getMetadata()),
                ([metadata]) => metadata,
            );
        const open = (file: File, range: Parameters<File['createReadStream']>[0]) =>
            Effect.suspend(() => {
                const body = file.createReadStream({ decompress: false, ...range });
                return Effect.tryPromise({ try: (signal) => once(body, 'readable', { signal }), catch: classify }).pipe(
                    Effect.onInterrupt(() => Effect.sync(() => body.destroy())),
                    Effect.as(Stream.fromAsyncIterable<Uint8Array, ReturnType<typeof classify>>(body, classify)),
                );
            });
        const read = Effect.fnUntraced(function* (key: string, conditions: Parameters<Provider['get']>[1], gone?: FileMetadata['generation']): Effect.fn.Return<Effect.Success<ReturnType<Provider['get']>>, Effect.Error<ReturnType<Provider['get']>>> {
            const metadata = yield* stat(key);
            const info = toObjectInfo(key, metadata);
            const range = yield* ObjectInfo.resolveRange(info, conditions);
            return yield* open(bucket.file(key, Struct.pick(metadata, ['generation'])), range).pipe(
                Effect.map((stream) => ({ info, range, stream })),
                Effect.catchIf(
                    ({ _tag }) => _tag === 'NotFound' && metadata.generation !== gone,
                    () => read(key, conditions, metadata.generation),
                ),
            );
        });
        return {
            isKey: (key) => key !== '.' && key !== '..',
            head: (key) => Effect.map(stat(key), (metadata) => toObjectInfo(key, metadata)),
            get: (key, conditions) => read(key, conditions),
            list: {
                entries: (scope, pageSize) =>
                    Stream.paginate(
                        undefined,
                        Effect.fnUntraced(function* (pageToken: string | undefined) {
                            const [files, , response] = yield* request(() => bucket.getFiles({ ...scope, autoPaginate: false, maxResults: Math.min(pageSize, MAX_RESULTS), ...(pageToken !== undefined && { pageToken }) }));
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
                const stored = yield* Effect.tap(stat(source.key), (metadata) => ObjectInfo.checkPreconditions(Effect.succeed(metadata), { ...(source.etag !== undefined && { ifMatch: source.etag }) }));
                const [, response] = yield* request(() => bucket.file(source.key, Struct.pick(stored, ['generation'])).copy(bucket.file(key), { ...(replaces && attributes), ...(condition.ifNoneMatch !== undefined && { preconditionOpts: { ifGenerationMatch: 0 } }) }));
                const { data } = yield* Effect.mapError(decodeRewrite(response), classify);
                return toObjectInfo(key, { ...attributes, ...data.resource });
            }),
            delete: { limit: 1, run: ([key]) => request(() => bucket.file(key).delete({ ignoreNotFound: true })) },
            endpoint: Effect.sync(() => new URL(`${storage.apiEndpoint}/${config.bucket}`)),
            sign: {
                maxExpiry: Duration.days(7),
                run: Effect.fnUntraced(function* (target, { attributes, size, overwrite, signedAt, expiresAt }) {
                    const { action, headers, queryParams } = yield* PresignedUrl.Request.matchOrElse(
                        target,
                        {
                            GetObject: () => Effect.succeed({ action: 'read' as const, headers: {}, queryParams: ObjectInfo.headers({ ...attributes, metadata: {} }, { attribute: 'response-', metadata: '' }) }),
                            PutObject: () => Effect.succeed({ action: 'write' as const, headers: { ...ObjectInfo.headers(attributes, { attribute: '', metadata: 'x-goog-meta-' }), ...(!overwrite && { 'x-goog-if-generation-match': '0' }) }, queryParams: {} }),
                            DeleteObject: () => Effect.succeed({ action: 'delete' as const, headers: {}, queryParams: {} }),
                        },
                        () => Effect.fail({ _tag: 'Unsupported' as const }),
                    );
                    const [url] = yield* request(() =>
                        bucket.file(target.key).getSignedUrl({ version: 'v4', action, queryParams, extensionHeaders: { ...headers, ...(action === 'write' && size !== undefined && { 'content-length': `${size}` }) }, accessibleAt: DateTime.toDateUtc(signedAt), expires: DateTime.toDateUtc(expiresAt) }),
                    );
                    return { url, headers };
                }),
            },
        };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gcs };
