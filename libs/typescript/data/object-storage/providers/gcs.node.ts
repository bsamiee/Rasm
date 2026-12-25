import { fromWritable } from '@effect/platform-node/NodeSink';
import { type FileMetadata, GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
import { DateTime, Duration, Effect, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { ObjectStorageError } from '#/errors';
import { ObjectInfo } from '#/object-info';
import { PresignedUrl } from '#/presigned-url';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_RESULTS = 1000;

// --- [TYPES] ---------------------------------------------------------------------------

const ListResponse = Schema.Struct({ data: Schema.Struct({ prefixes: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), nextPageToken: Schema.optionalKey(Schema.NonEmptyString) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeList = Schema.decodeUnknownEffect(ListResponse);
const fail = ObjectStorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));
const request = <A>(run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: fail });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gcs = ObjectStorage.driver(({ storage: opened, options, digestMetadataKey, ...config }: { readonly bucket: string; readonly storage?: Storage; readonly options?: StorageOptions; readonly digestMetadataKey?: string }) =>
    Effect.sync(() => {
        const storage = opened ?? new Storage(options);
        const bucket = storage.bucket(config.bucket);
        const describe = (key: string, { size = 0, updated, metadata, ...held }: FileMetadata) => {
            const custom = UndefinedOr.map(metadata, Record.filter(Predicate.isString));
            return { ...held, key, size: Number(size), lastModified: updated, metadata: custom, digest: UndefinedOr.map(digestMetadataKey, (name) => custom?.[name]) };
        };
        const stat = (key: string) =>
            Effect.map(
                request(() => bucket.file(key).getMetadata()),
                ([metadata]) => metadata,
            );
        return {
            head: (key) => Effect.map(stat(key), (metadata) => describe(key, metadata)),
            get: Effect.fnUntraced(function* (key, conditions) {
                const metadata = yield* stat(key);
                const info = describe(key, metadata);
                const range = yield* ObjectInfo.resolveRead(info, conditions);
                return { info, range, stream: Stream.suspend(() => Stream.fromAsyncIterable<Uint8Array, ReturnType<typeof fail>>(bucket.file(key, Struct.pick(metadata, ['generation'])).createReadStream({ decompress: false, ...range }), fail)) };
            }),
            list: {
                entries: (scope, pageSize) =>
                    Stream.paginate(
                        undefined,
                        Effect.fnUntraced(function* (pageToken: string | undefined) {
                            const [files, , response] = yield* request(() => bucket.getFiles({ ...scope, autoPaginate: false, maxResults: Math.min(pageSize, MAX_RESULTS), ...(pageToken !== undefined && { pageToken }) }));
                            const { data } = yield* Effect.mapError(decodeList(response), fail);
                            return [[...files.map(({ name, metadata }) => describe(name, metadata)), ...data.prefixes], Option.fromUndefinedOr(data.nextPageToken)] as const;
                        }),
                    ),
            },
            put: Effect.fnUntraced(function* (key, stream, { attributes, size = Number.POSITIVE_INFINITY, partSize, condition }) {
                const file = bucket.file(key);
                const held = yield* condition.ifMatch === undefined ? Effect.undefined : Effect.tap(stat(key), (metadata) => ObjectInfo.rejectChanged(Effect.succeed(metadata), condition));
                yield* Stream.run(
                    stream,
                    fromWritable({
                        evaluate: () =>
                            file.createWriteStream({
                                resumable: size > partSize,
                                metadata: attributes,
                                preconditionOpts: held === undefined ? { ...(condition.ifNoneMatch !== undefined && { ifGenerationMatch: 0 }) } : Struct.renameKeys(Struct.pick(held, ['generation', 'metageneration']), { generation: 'ifGenerationMatch', metageneration: 'ifMetagenerationMatch' }),
                            }),
                        onError: fail,
                    }),
                );
                return describe(key, file.metadata);
            }),
            copy: (sourceKey, destinationKey, { attributes, condition }) => request(() => bucket.file(sourceKey).copy(bucket.file(destinationKey), { ...attributes, ...(condition.ifNoneMatch !== undefined && { preconditionOpts: { ifGenerationMatch: 0 } }) })),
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
