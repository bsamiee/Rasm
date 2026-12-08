import { AwsClient } from 'aws4fetch';
import { Array, ByteSize, Cause, Config, Context, type DateTime, Duration, Effect, Layer, Option, Order, pipe, Predicate, Record, Redacted, Schema, Stream, String, Struct } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import type { ObjectStore } from 'partial-content';
import { type ServeContext, type ServeObjectOptions, serveObject } from 'partial-content/web';
import { StorageError } from '#/errors';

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
    readonly endpoint?: Effect.Effect<URL, StorageError>;
    readonly head: (key: string) => Effect.Effect<Option.Option<ObjectInfo>, StorageError>;
    readonly get: (key: string, options: { readonly range?: ByteRange | undefined; readonly ifMatch?: string | undefined }) => Effect.Effect<{ readonly info: ObjectInfo; readonly stream: Stream.Stream<Uint8Array, StorageError> }, StorageError>;
    readonly put: (
        key: string,
        stream: Stream.Stream<Uint8Array, StorageError>,
        options: { readonly size?: ByteSize.ByteSize | undefined; readonly contentType?: string | undefined; readonly contentEncoding?: string | undefined; readonly cacheControl?: string | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined } & (
            | { readonly ifNoneMatch?: '*' | undefined; readonly ifMatch?: never }
            | { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: never }
        ),
    ) => Effect.Effect<ObjectInfo, StorageError>;
    readonly delete: (key: string) => Effect.Effect<void, StorageError>;
    readonly deleteMany?: (keys: readonly string[]) => Effect.Effect<void, StorageError>;
    readonly copy?: (sourceKey: string, destinationKey: string, options: { readonly contentType?: string | undefined; readonly ifNoneMatch?: '*' | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined }) => Effect.Effect<void, StorageError>;
    readonly list: (options: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined; readonly limit: number }) => Stream.Stream<ObjectInfo | string, StorageError>;
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<void, StorageError>;
    readonly sign?: (request: Request, options: { readonly expiresIn?: Duration.Input | undefined; readonly size?: ByteSize.ByteSize | undefined; readonly contentType?: string | undefined }) => Effect.Effect<Signed, StorageError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const multipart = { partSize: ByteSize.mebibytes(5), parts: 10_000 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PartNumber = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: multipart.parts }));
const UploadRequest = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('UploadPart'), method: Schema.tag('PUT'), key: Schema.String, uploadId: Schema.String, partNumber: PartNumber }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('PutObject'), method: Schema.tag('PUT'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CompleteMultipartUpload'), method: Schema.tag('POST'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CreateMultipartUpload'), method: Schema.tag('POST'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('ListParts'), method: Schema.tag('GET'), key: Schema.String, uploadId: Schema.String, partNumberMarker: Schema.optional(PartNumber) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('AbortMultipartUpload'), method: Schema.tag('DELETE'), key: Schema.String, uploadId: Schema.String }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Request = Schema.Union([...UploadRequest.members, Schema.Struct({ _tag: Schema.tagDefaultOmit('GetObject'), method: Schema.tag('GET'), key: Schema.String })]).pipe(Schema.toTaggedUnion('_tag'));
type Request = typeof Request.Type;
class ByteRange extends Schema.Opaque<ByteRange>()(Schema.Struct({ start: Schema.Natural, end: Schema.optional(Schema.Natural) }).check(Schema.makeFilter(({ start, end = start }) => end >= start))) {}
class Signed extends Schema.Opaque<Signed>()(Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: ({ objects, endpoint = StorageError.of({ _tag: 'Unsupported' }, 'endpoint')(), get, put, list, deleteMany, copy, abortUpload = (key) => StorageError.of({ _tag: 'Unsupported' }, 'abort', key)(), sign = (target) => StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(), ...operations }: Backend) =>
        Effect.succeed({
            ...operations,
            endpoint,
            abortUpload,
            get: (key: string, options: Parameters<Backend['get']>[1] = {}) =>
                Effect.when(StorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', key)(), Effect.succeed(Option.fromUndefinedOr(options.range).pipe(Option.exists(Predicate.not(Schema.is(ByteRange)))))).pipe(
                    Effect.andThen(get(key, options)),
                    Effect.map(({ info, stream }) => ({ info, stream, bytes: Stream.mkUint8Array(stream) })),
                ),
            put: (key: string, body: Uint8Array | string | Stream.Stream<Uint8Array, StorageError>, options: Parameters<Backend['put']>[2] = {}) => {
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
                    Effect.flatMap(Effect.fromOption(StorageError.of({ _tag: 'Unavailable' }, 'copy', destinationKey))),
                    Effect.mapError(({ reason, key, cause }) => StorageError.of(reason, 'copy', Option.getOrUndefined(key))(cause)),
                ),
            sign: (target: Request, options: Parameters<typeof sign>[1] = {}) => sign(target, options),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const served = serveObject(objects, {
                    ...options,
                    onError: (error, { operation, key }) => {
                        StorageError.of({ _tag: 'Unavailable' }, Schema.is(StorageError.fields.operation)(operation) ? operation : 'get', key)(error).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>);
                    },
                });
                const signals = Option.toArray(Option.liftPredicate(request.source, (source) => source instanceof globalThis.Request)).map(Struct.get('signal'));
                return HttpServerResponse.fromWeb(yield* Effect.promise((signal) => served({ method: request.method, headers: { get: (name) => Option.getOrNull(Headers.get(request.headers, name)) }, signal: AbortSignal.any([signal, ...signals]) }, object)));
            }),
        }),
}) {
    // --- [MODELS]

    static readonly multipart = multipart;
    static readonly UploadRequest = UploadRequest;
    static readonly Request = Request;
    static readonly Signed = Signed;
    static readonly awsEnvConfig = Config.all({
        endpoint: Config.NonEmptyString('AWS_ENDPOINT_URL_S3'),
        publicEndpoint: Config.option(Config.NonEmptyString('S3_PUBLIC_ENDPOINT_URL')),
        region: Config.NonEmptyString('AWS_REGION'),
        accessKeyId: Config.Redacted('AWS_ACCESS_KEY_ID'),
        secretAccessKey: Config.Redacted('AWS_SECRET_ACCESS_KEY'),
        sessionToken: Config.option(Config.Redacted('AWS_SESSION_TOKEN')),
    });

    // --- [OPERATIONS]

    static readonly layers = <C, E, R>(make: (config: C) => Effect.Effect<ObjectStorage['Service'], E, R>) => ({
        layer: (config: C) => Layer.effect(ObjectStorage, make(config)),
        layerConfig: (config: Config.Config<C>) => config.pipe(Effect.flatMap(make), Layer.effect(ObjectStorage)),
    });
    static readonly signExpiry = (key: string, expiresIn: Duration.Input = Duration.minutes(15), maximum: Duration.Duration = Duration.days(7)) =>
        Duration.fromInputUnsafe(expiresIn).pipe(Duration.max(Duration.seconds(1)), Option.liftPredicate(Predicate.and(Duration.isFinite, Duration.isLessThanOrEqualTo(maximum))), Effect.fromOption(StorageError.of({ _tag: 'ExpiryOutOfRange' }, 'sign', key)));
    static readonly preconditionFails = (current: Option.Option<Pick<ObjectInfo, 'etag'>>, { ifMatch, ifNoneMatch }: { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: '*' | undefined }) =>
        (ifNoneMatch === '*' && Option.isSome(current)) || (ifMatch !== undefined && !Option.exists(current, ({ etag }) => ifMatch === '*' || etag === ifMatch));
    static readonly resolveRead = Effect.fnUntraced(function* (info: ObjectInfo, { range, ifMatch }: Parameters<Backend['get']>[1]) {
        const size = ByteSize.toNumberUnsafe(info.size);
        const served = Option.map(Option.fromUndefinedOr(range), ({ start, end = size - 1 }) => ({ start, end: Math.min(end, size - 1) }));
        yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'get', info.key)(), Effect.succeed(ObjectStorage.preconditionFails(Option.some(info), { ifMatch })));
        yield* Effect.when(StorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', info.key)(), Effect.succeed(served.pipe(Option.exists(({ start }) => start >= size))));
        return {
            info: {
                ...info,
                ...served.pipe(
                    Option.map(({ start, end }) => ({ size: ByteSize.bytes(end - start + 1) })),
                    Option.getOrUndefined,
                ),
            },
            range: served,
        };
    });
    static readonly groupEntries = <A extends Pick<ObjectInfo, 'key'>>(items: Iterable<A>, { prefix = '', delimiter }: Parameters<Backend['list']>[0]) =>
        Array.dedupeAdjacent(
            Iterator.from(items)
                .filter(({ key }) => key.startsWith(prefix))
                .toArray()
                .toSorted(Order.mapInput(Order.String, ({ key }: A) => key))
                .map((info) =>
                    pipe(
                        Option.fromUndefinedOr(delimiter),
                        Option.flatMap((separator) => Option.map(String.indexOf(separator, prefix.length)(info.key), (cut) => info.key.slice(0, cut + separator.length))),
                        Option.getOrElse((): A | string => info),
                    ),
                ),
        );
    static readonly sigV4 = (bucket: string, config: Config.Success<typeof ObjectStorage.awsEnvConfig>) => {
        const signer = new AwsClient({
            accessKeyId: Redacted.value(config.accessKeyId),
            secretAccessKey: Redacted.value(config.secretAccessKey),
            service: 's3',
            region: config.region,
            ...config.sessionToken.pipe(
                Option.map((token) => ({ sessionToken: Redacted.value(token) })),
                Option.getOrUndefined,
            ),
        });
        const endpoint = Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
            Effect.flatMap((request) =>
                Effect.fromResult(
                    Url.fromString(
                        Option.getOrElse(config.publicEndpoint, () => config.endpoint),
                        request.pipe(Option.flatMap(HttpServerRequest.toURL), Option.getOrUndefined),
                    ),
                ),
            ),
            Effect.mapError(StorageError.of({ _tag: 'Unavailable' }, 'endpoint')),
        );
        return {
            endpoint,
            sign: Effect.fnUntraced(function* (target: Request, options: Parameters<NonNullable<Backend['sign']>>[1]) {
                const [duration, at] = yield* Effect.all([ObjectStorage.signExpiry(target.key, options.expiresIn), endpoint]);
                const contentType = Record.getSomes({ 'Content-Type': Option.fromUndefinedOr(options.contentType) });
                const {
                    query = {},
                    headers = {},
                    signed = {},
                }: Partial<Record<'query' | 'headers' | 'signed', Record.ReadonlyRecord<string, string>>> = Request.match(target, {
                    GetObject: () => ({}),
                    UploadPart: ({ uploadId, partNumber }) => ({ query: { partNumber: `${partNumber}`, uploadId } }),
                    PutObject: () => ({ headers: { ...contentType, 'If-None-Match': '*' }, signed: Record.getSomes({ 'Content-Length': Option.map(Option.fromUndefinedOr(options.size), (size) => `${ByteSize.toBigInt(size)}`) }) }),
                    CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: { 'If-None-Match': '*' } }),
                    CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: contentType }),
                    ListParts: ({ uploadId, partNumberMarker }) => ({ query: { uploadId, ...Record.getSomes({ 'part-number-marker': Option.map(Option.fromUndefinedOr(partNumberMarker), (marker) => `${marker}`) }) } }),
                    AbortMultipartUpload: ({ uploadId }) => ({ query: { uploadId } }),
                });
                const path = [bucket, ...target.key.split('/')]
                    .map(encodeURIComponent)
                    .join('/')
                    .replaceAll(/[!'()*]/gu, (char) => `%${(char.codePointAt(0) ?? 0).toString(16).toUpperCase()}`);
                const location = pipe(at, Url.setPathname(`${at.pathname.replace(/\/?$/u, '/')}${path}`), Url.setUrlParams({ ...query, 'X-Amz-Expires': `${Math.floor(Duration.toSeconds(duration))}` }));
                const { url } = yield* Effect.tryPromise({
                    try: () => signer.sign(location, { method: target.method, headers: { ...headers, ...signed }, aws: { signQuery: true, allHeaders: true } }),
                    catch: StorageError.of({ _tag: 'Unavailable' }, 'sign', target.key),
                });
                return Signed.make({ url, headers });
            }),
        };
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
