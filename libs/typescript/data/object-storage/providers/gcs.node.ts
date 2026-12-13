import { fromWritable } from '@effect/platform-node/NodeSink';
import { type FileMetadata, GaxiosError, Storage, type StorageOptions } from '@google-cloud/storage';
import { ByteSize, DateTime, Effect, Option, Predicate, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { gcsStore } from 'partial-content/gcs';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';
import { Provider } from '#/providers/provider';
import { ObjectStorage } from '#/storage';

// --- [MODELS] --------------------------------------------------------------------------

const ListResponse = Schema.Struct({ data: Schema.Struct({ prefixes: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), nextPageToken: Schema.optionalKey(Schema.NonEmptyString) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify({}, (cause) => (cause instanceof GaxiosError ? { status: cause.status ?? cause.response?.status, headers: cause.response?.headers } : { status: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? cause.code : undefined }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gcs = Provider.layers(
    Effect.fnUntraced(function* (config: { readonly bucket: string; readonly storage?: Storage; readonly options?: StorageOptions; readonly digestMetadataKey?: string }) {
        const storage = config.storage ?? (yield* Effect.sync(() => new Storage(config.options)));
        const bucket = storage.bucket(config.bucket);
        const fileInfo = (key: string, metadata: FileMetadata) => {
            const custom = UndefinedOr.map(metadata.metadata, Record.filter(Predicate.isString));
            return {
                key,
                size: ByteSize.bytes(Number(metadata.size ?? 0)),
                contentType: metadata.contentType,
                etag: metadata.etag,
                lastModified: Option.fromUndefinedOr(metadata.updated).pipe(Option.flatMap(DateTime.make), Option.getOrUndefined),
                contentEncoding: metadata.contentEncoding,
                digest: UndefinedOr.map(config.digestMetadataKey, (name) => custom?.[name]),
                metadata: custom,
            };
        };
        return yield* ObjectStorage.make({
            objects: gcsStore({
                storage: {
                    bucket: () => ({
                        file: (key, opts) => {
                            const file = bucket.file(key, opts);
                            return {
                                getMetadata: () => file.getMetadata().then(([{ size = '', metadata = {}, ...fields }]) => [{ ...fields, size: String(size), metadata: Record.filter(metadata, Predicate.isString) }]),
                                createReadStream: (readOpts) => file.createReadStream(readOpts),
                                getSignedUrl: (signing) => file.getSignedUrl(signing),
                            };
                        },
                    }),
                },
                bucket: config.bucket,
                reservedPrefix: '',
                ...Struct.pick(config, ['digestMetadataKey']),
            }),
            head: (key) =>
                Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('head', key) }).pipe(
                    Effect.map(([metadata]) => Option.some(fileInfo(key, metadata))),
                    Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
                ),
            get: Effect.fnUntraced(function* (key, options) {
                const [metadata] = yield* Effect.tryPromise({ try: () => bucket.file(key).getMetadata(), catch: fail('get', key) });
                const { info, range } = yield* Provider.resolveRead(fileInfo(key, metadata), options);
                return {
                    info,
                    stream: Stream.fromAsyncIterable<Uint8Array, ObjectStorageError>(bucket.file(key, Struct.pick(metadata, ['generation'])).createReadStream({ decompress: false, ...Option.getOrUndefined(range) }), (cause) => {
                        const error = fail('get', key)(cause);
                        return options.ifMatch !== undefined && error.reason._tag === 'NotFound' ? ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(cause) : error;
                    }),
                };
            }),
            put: Effect.fnUntraced(function* (key, stream, options) {
                const file = bucket.file(key);
                const current = yield* (options.ifMatch === undefined ? Effect.succeedNone : Effect.asSome(Effect.tryPromise({ try: () => file.getMetadata(), catch: fail('put', key) }))).pipe(
                    Effect.map(Option.map(([metadata]) => metadata)),
                    Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.succeedNone),
                    Effect.filterOrFail(
                        (held) => !Provider.preconditionFails(held, options),
                        () => ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'put', key)(),
                    ),
                );
                yield* Stream.run(
                    stream,
                    fromWritable({
                        evaluate: () =>
                            file.createWriteStream({
                                preconditionOpts: Option.match(current, {
                                    onNone: () => ({ ...UndefinedOr.map(options.ifNoneMatch, () => ({ ifGenerationMatch: 0 })) }),
                                    onSome: (held) => Struct.renameKeys(Struct.pick(held, ['generation', 'metageneration']), { generation: 'ifGenerationMatch', metageneration: 'ifMetagenerationMatch' }),
                                }),
                                metadata: {
                                    ...UndefinedOr.map(options.contentType, (contentType) => ({ contentType })),
                                    ...UndefinedOr.map(options.contentEncoding, (contentEncoding) => ({ contentEncoding })),
                                    ...UndefinedOr.map(options.cacheControl, (cacheControl) => ({ cacheControl })),
                                    ...UndefinedOr.map(options.metadata, (metadata) => ({ metadata: { ...metadata } })),
                                },
                            }),
                        onError: fail('put', key),
                    }),
                );
                return fileInfo(key, file.metadata);
            }),
            delete: (key) => Effect.tryPromise({ try: () => bucket.file(key).delete({ ignoreNotFound: true }), catch: fail('delete', key) }),
            copy: (sourceKey, destinationKey, options) =>
                Effect.tryPromise({
                    try: () =>
                        bucket.file(sourceKey).copy(bucket.file(destinationKey), {
                            ...UndefinedOr.map(options.ifNoneMatch, () => ({ preconditionOpts: { ifGenerationMatch: 0 } })),
                            ...UndefinedOr.map(options.contentType, (contentType) => ({ contentType })),
                            ...UndefinedOr.map(options.metadata, (metadata) => ({ metadata: { ...metadata } })),
                        }),
                    catch: fail('copy', destinationKey),
                }),
            list: ({ prefix, delimiter, limit }) =>
                Stream.paginate(
                    undefined,
                    Effect.fnUntraced(function* (pageToken: string | undefined) {
                        const [files, , response] = yield* Effect.tryPromise({ try: () => bucket.getFiles({ autoPaginate: false, maxResults: Math.min(limit, 1000), ...Record.filter({ prefix, delimiter, pageToken }, Predicate.isString) }), catch: fail('list', prefix) });
                        const { data } = yield* Schema.decodeUnknownEffect(ListResponse)(response).pipe(Effect.catchTag('SchemaError', fail('list', prefix)));
                        return [[...files.map((file) => fileInfo(file.name, file.metadata)), ...data.prefixes], Option.fromUndefinedOr(data.nextPageToken)] as const;
                    }),
                ),
            sign: Effect.fnUntraced(function* (target, options) {
                const contentType = { ...UndefinedOr.map(options.contentType, (value) => ({ contentType: value })) };
                const request = yield* Presigned.Request.matchOrElse(
                    target,
                    {
                        GetObject: () => Effect.succeed({ action: 'read' as const, headers: {}, config: {} }),
                        PutObject: () =>
                            Effect.succeed({
                                action: 'write' as const,
                                headers: { 'x-goog-if-generation-match': '0', ...Struct.renameKeys(contentType, { contentType: 'Content-Type' }) },
                                config: { ...contentType, extensionHeaders: { 'x-goog-if-generation-match': '0', ...UndefinedOr.map(options.size, (size) => ({ 'content-length': `${ByteSize.toBigInt(size)}` })) } },
                            }),
                    },
                    () => ObjectStorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
                );
                const [now, duration] = yield* Effect.all([DateTime.now, Provider.signExpiry(target.key, options.expiresIn)]);
                const [url] = yield* Effect.tryPromise({
                    try: () => bucket.file(target.key).getSignedUrl({ version: 'v4', action: request.action, accessibleAt: DateTime.toDateUtc(now), expires: now.pipe(DateTime.addDuration(duration), DateTime.toDateUtc), ...request.config }),
                    catch: fail('sign', target.key),
                });
                return Presigned.make({ url, headers: request.headers });
            }),
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gcs };
