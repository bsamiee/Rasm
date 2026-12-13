import { ByteSize, Cause, Config, Context, type DateTime, type Duration, Effect, Option, pipe, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { ObjectStore } from 'partial-content';
import { type ServeContext, type ServeObjectOptions, serveObject } from 'partial-content/web';
import { ObjectStorageError } from '#/errors';
import type { Presigned } from '#/presigned';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObjectInfo {
    readonly key: string;
    readonly size: ByteSize.ByteSize;
    readonly contentType?: string | undefined;
    readonly etag?: string | undefined;
    readonly lastModified?: DateTime.Utc | undefined;
    readonly contentEncoding?: string | undefined;
    readonly digest?: string | undefined;
    readonly metadata?: Record.ReadonlyRecord<string, string> | undefined;
}
interface Backend {
    readonly objects: ObjectStore;
    readonly endpoint?: Effect.Effect<URL, ObjectStorageError>;
    readonly head: (key: string) => Effect.Effect<Option.Option<ObjectInfo>, ObjectStorageError>;
    readonly get: (key: string, options: { readonly range?: ByteRange | undefined; readonly ifMatch?: string | undefined }) => Effect.Effect<{ readonly info: ObjectInfo; readonly stream: Stream.Stream<Uint8Array, ObjectStorageError> }, ObjectStorageError>;
    readonly put: (
        key: string,
        stream: Stream.Stream<Uint8Array, ObjectStorageError>,
        options: { readonly size?: ByteSize.ByteSize | undefined; readonly contentType?: string | undefined; readonly contentEncoding?: string | undefined; readonly cacheControl?: string | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined } & (
            | { readonly ifNoneMatch?: '*' | undefined; readonly ifMatch?: never }
            | { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: never }
        ),
    ) => Effect.Effect<ObjectInfo, ObjectStorageError>;
    readonly delete: (key: string) => Effect.Effect<void, ObjectStorageError>;
    readonly deleteMany?: (keys: readonly string[]) => Effect.Effect<void, ObjectStorageError>;
    readonly copy?: (sourceKey: string, destinationKey: string, options: { readonly contentType?: string | undefined; readonly ifNoneMatch?: '*' | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined }) => Effect.Effect<void, ObjectStorageError>;
    readonly list: (options: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined; readonly limit: number }) => Stream.Stream<ObjectInfo | string, ObjectStorageError>;
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<void, ObjectStorageError>;
    readonly sign?: (request: typeof Presigned.Request.Type, options: { readonly expiresIn?: Duration.Input | undefined; readonly size?: ByteSize.ByteSize | undefined; readonly contentType?: string | undefined }) => Effect.Effect<Presigned, ObjectStorageError>;
}

// --- [MODELS] --------------------------------------------------------------------------

class ByteRange extends Schema.Opaque<ByteRange>()(Schema.Struct({ start: Schema.Natural, end: Schema.optional(Schema.Natural) }).check(Schema.makeFilter(({ start, end = start }) => end >= start))) {}

const isByteRange = Schema.is(ByteRange);
const isOperation = Schema.is(ObjectStorageError.fields.operation);

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: ({
        objects,
        endpoint = ObjectStorageError.of({ _tag: 'Unsupported' }, 'endpoint')(),
        get,
        put,
        list,
        deleteMany,
        copy,
        abortUpload = (key) => ObjectStorageError.of({ _tag: 'Unsupported' }, 'abort', key)(),
        sign = (target) => ObjectStorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
        ...operations
    }: Backend) =>
        Effect.succeed({
            ...operations,
            endpoint,
            abortUpload,
            get: (key: string, options: Parameters<Backend['get']>[1] = {}) =>
                (options.range !== undefined && !isByteRange(options.range) ? ObjectStorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', key)() : Effect.void).pipe(
                    Effect.andThen(get(key, options)),
                    Effect.map(({ info, stream }) => ({ info, stream, bytes: Stream.mkUint8Array(stream) })),
                ),
            put: (key: string, body: Uint8Array | string | Stream.Stream<Uint8Array, ObjectStorageError>, options: Parameters<Backend['put']>[2] = {}) => {
                const bytes = Predicate.isString(body) ? new TextEncoder().encode(body) : body;
                return Stream.isStream(bytes) ? put(key, bytes, options) : put(key, Stream.make(bytes), { ...options, size: ByteSize.bytes(bytes.byteLength) });
            },
            list: ({ limit = Number.POSITIVE_INFINITY, prefix, delimiter }: Partial<Parameters<Backend['list']>[0]> = {}) => Stream.take(list({ ...Record.filter({ prefix, delimiter }, Predicate.isTruthy), limit: Math.floor(limit) }), limit),
            deleteMany: (keys: readonly string[]) => deleteMany?.(keys) ?? Effect.forEach(keys, operations.delete, { concurrency: 16, discard: true }),
            copy: (sourceKey: string, destinationKey: string, options: Parameters<NonNullable<Backend['copy']>>[2] = {}) =>
                pipe(
                    copy?.(sourceKey, destinationKey, options) ??
                        Effect.flatMap(get(sourceKey, {}), ({ info, stream }) => put(destinationKey, stream, { size: info.size, contentType: options.contentType ?? info.contentType, contentEncoding: info.contentEncoding, ifNoneMatch: options.ifNoneMatch, metadata: options.metadata ?? info.metadata })),
                    Effect.andThen(operations.head(destinationKey)),
                    Effect.flatMap(Effect.fromOption(ObjectStorageError.of({ _tag: 'Unavailable' }, 'copy', destinationKey))),
                    Effect.mapError(({ reason, key, cause }) => ObjectStorageError.of(reason, 'copy', Option.getOrUndefined(key))(cause)),
                ),
            sign: (target: typeof Presigned.Request.Type, options: Parameters<typeof sign>[1] = {}) => sign(target, options),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const served = serveObject(objects, {
                    ...options,
                    onError: (error, { operation, key }) => {
                        ObjectStorageError.of({ _tag: 'Unavailable' }, isOperation(operation) ? operation : 'get', key)(error).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>);
                    },
                });
                const signals = Option.toArray(Option.liftPredicate(request.source, (source) => source instanceof globalThis.Request)).map(Struct.get('signal'));
                return HttpServerResponse.fromWeb(yield* Effect.promise((signal) => served({ method: request.method, headers: { get: (name) => Option.getOrNull(Headers.get(request.headers, name)) }, signal: AbortSignal.any([signal, ...signals]) }, object)));
            }),
        }),
}) {
    // --- [MODELS]

    static readonly awsEnvConfig = Config.all({
        endpoint: Config.NonEmptyString('AWS_ENDPOINT_URL_S3'),
        publicEndpoint: Config.option(Config.NonEmptyString('S3_PUBLIC_ENDPOINT_URL')),
        region: Config.NonEmptyString('AWS_REGION'),
        accessKeyId: Config.Redacted('AWS_ACCESS_KEY_ID'),
        secretAccessKey: Config.Redacted('AWS_SECRET_ACCESS_KEY'),
        sessionToken: Config.option(Config.Redacted('AWS_SESSION_TOKEN')),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
