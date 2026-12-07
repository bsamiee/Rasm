import { AwsClient } from 'aws4fetch';
import { Array, ByteSize, Cause, Config, Context, type DateTime, Duration, Effect, Layer, Match, Option, Order, pipe, Predicate, type Record, Redacted, Result, Schema, type Scope, Stream } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import type { ObjectStore } from 'partial-content';
import { type ServeContext, type ServeObjectOptions, serveObjectRaw } from 'partial-content/web';
import { StorageError } from '#/error';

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
    readonly get: (key: string, options: { readonly range?: { readonly start: number; readonly end?: number | undefined } | undefined; readonly ifMatch?: string | undefined }) => Effect.Effect<{ readonly info: ObjectInfo; readonly stream: Stream.Stream<Uint8Array, StorageError> }, StorageError>;
    readonly put: (
        key: string,
        bytes: Uint8Array<ArrayBuffer>,
        options: { readonly contentType?: string | undefined; readonly contentEncoding?: string | undefined; readonly cacheControl?: string | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined } & (
            | { readonly ifNoneMatch?: '*' | undefined; readonly ifMatch?: never }
            | { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: never }
        ),
    ) => Effect.Effect<ObjectInfo, StorageError>;
    readonly delete: (key: string) => Effect.Effect<void, StorageError>;
    readonly deleteMany?: (keys: readonly string[]) => Effect.Effect<void, StorageError>;
    readonly copy?: (sourceKey: string, destinationKey: string, options: { readonly contentType?: string | undefined; readonly ifNoneMatch?: '*' | undefined; readonly metadata?: Record.ReadonlyRecord<string, string> | undefined }) => Effect.Effect<ObjectInfo, StorageError>;
    readonly list: (options: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined; readonly limit: number }) => Stream.Stream<{ readonly _tag: 'Object'; readonly info: ObjectInfo } | { readonly _tag: 'Prefix'; readonly prefix: string }, StorageError>;
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<void, StorageError>;
    readonly sign?: (request: Request, options: { readonly expiresIn?: Duration.Input | undefined; readonly size?: ByteSize.ByteSize | undefined; readonly contentType?: string | undefined }) => Effect.Effect<Signed, StorageError>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGN_EXPIRY = { default: Duration.minutes(15), minimum: Duration.seconds(1), maximum: Duration.days(7) } as const;
const ENCODER = new TextEncoder();
const awsEnvConfig = Config.all({
    endpoint: Config.NonEmptyString('AWS_ENDPOINT_URL_S3'),
    publicEndpoint: Config.option(Config.NonEmptyString('S3_PUBLIC_ENDPOINT_URL')),
    region: Config.NonEmptyString('AWS_REGION'),
    accessKeyId: Config.Redacted('AWS_ACCESS_KEY_ID'),
    secretAccessKey: Config.Redacted('AWS_SECRET_ACCESS_KEY'),
    sessionToken: Config.option(Config.Redacted('AWS_SESSION_TOKEN')),
});

// --- [MODELS] --------------------------------------------------------------------------

const UploadRequest = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('UploadPart'), method: Schema.tag('PUT'), key: Schema.String, uploadId: Schema.String, partNumber: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10_000 })) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('PutObject'), method: Schema.tag('PUT'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CompleteMultipartUpload'), method: Schema.tag('POST'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CreateMultipartUpload'), method: Schema.tag('POST'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('ListParts'), method: Schema.tag('GET'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('AbortMultipartUpload'), method: Schema.tag('DELETE'), key: Schema.String, uploadId: Schema.String }),
]).pipe(Schema.toTaggedUnion('_tag'));
const Request = Schema.Union([...UploadRequest.members, Schema.Struct({ _tag: Schema.tagDefaultOmit('GetObject'), method: Schema.tag('GET'), key: Schema.String })]).pipe(Schema.toTaggedUnion('_tag'));
type Request = typeof Request.Type;
class Signed extends Schema.Opaque<Signed>()(Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: ({ objects, endpoint, get, put, list, deleteMany, copy, abortUpload, sign, ...operations }: Backend) =>
        Effect.succeed({
            ...operations,
            get: (key: string, options: Parameters<Backend['get']>[1] = {}) =>
                Effect.when(StorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', key)(), Effect.succeed(Option.fromUndefinedOr(options.range).pipe(Option.exists(({ start, end = start }) => !(Number.isSafeInteger(start) && Number.isSafeInteger(end) && start >= 0 && end >= start))))).pipe(
                    Effect.andThen(get(key, options)),
                    Effect.map(({ info, stream }) => ({ info, stream, bytes: Stream.mkUint8Array(stream) })),
                ),
            put: (key: string, body: Uint8Array | string | Stream.Stream<Uint8Array, StorageError>, options: Parameters<Backend['put']>[2] = {}) =>
                Match.value(body).pipe(
                    Match.when(Predicate.isString, (text) => Effect.succeed(ENCODER.encode(text))),
                    Match.when(Stream.isStream, (stream) => Stream.mkUint8Array(stream)),
                    Match.orElse((bytes) => Effect.succeed(new Uint8Array(bytes))),
                    Effect.flatMap((bytes) => put(key, bytes, options)),
                ),
            list: ({ prefix, delimiter, limit = Number.POSITIVE_INFINITY }: Partial<Parameters<Backend['list']>[0]> = {}) => Stream.take(list({ prefix: prefix === '' ? undefined : prefix, delimiter: delimiter === '' ? undefined : delimiter, limit: Math.floor(limit) }), limit),
            deleteMany: (keys: readonly string[]) => deleteMany?.(keys) ?? Effect.forEach(keys, operations.delete, { concurrency: 16, discard: true }),
            copy: (sourceKey: string, destinationKey: string, options: Parameters<NonNullable<Backend['copy']>>[2] = {}) =>
                copy?.(sourceKey, destinationKey, options) ??
                Effect.gen(function* () {
                    const { info, stream } = yield* get(sourceKey, {});
                    return yield* put(destinationKey, yield* Stream.mkUint8Array(stream), { contentType: options.contentType ?? info.contentType, contentEncoding: info.contentEncoding, ifNoneMatch: options.ifNoneMatch, metadata: options.metadata ?? info.metadata });
                }).pipe(Effect.mapError(({ reason, key, cause }) => StorageError.of(reason, 'copy', Option.getOrUndefined(key))(cause))),
            endpoint: endpoint ?? StorageError.of({ _tag: 'Unsupported' }, 'endpoint')(),
            abortUpload: (key: string, uploadId: string) => abortUpload?.(key, uploadId) ?? StorageError.of({ _tag: 'Unsupported' }, 'abort', key)(),
            sign: (target: Request, options: Parameters<NonNullable<Backend['sign']>>[1] = {}) => sign?.(target, options) ?? StorageError.of({ _tag: 'Unsupported' }, 'sign', target.key)(),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const requestSignal = Predicate.hasProperty(request.source, 'signal') && request.source.signal instanceof AbortSignal ? request.source.signal : undefined;
                const served = serveObjectRaw(objects, {
                    ...options,
                    onError: (error, { operation, key }) => {
                        StorageError.of({ _tag: 'Unavailable' }, Schema.is(StorageError.fields.operation)(operation) ? operation : 'get', key)(error).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>);
                    },
                });
                const raw = yield* Effect.promise((signal) => served({ method: request.method, headers: { get: (name) => Option.getOrNull(Headers.get(request.headers, name)) }, signal: requestSignal === undefined ? signal : AbortSignal.any([signal, requestSignal]) }, object));
                const responseHeaders = Headers.fromInput(raw.headers);
                return Match.value(raw.body).pipe(
                    Match.when(Predicate.isNull, () => HttpServerResponse.empty({ status: raw.status, statusText: raw.statusText, headers: responseHeaders })),
                    Match.when(
                        (body): body is Uint8Array<ArrayBuffer> => ArrayBuffer.isView(body),
                        (bytes) => HttpServerResponse.uint8Array(bytes, { status: raw.status, statusText: raw.statusText, headers: responseHeaders }),
                    ),
                    Match.orElse((body) => {
                        const contentLength = Headers.get(responseHeaders, 'content-length').pipe(
                            Option.filter((value) => /^\d+$/u.test(value)),
                            Option.map(Number),
                            Option.filter(Number.isSafeInteger),
                            Option.getOrUndefined,
                        );
                        return HttpServerResponse.stream(
                            Stream.fromReadableStream({
                                evaluate: () => body,
                                onError: StorageError.of({ _tag: 'Unavailable' }, 'get', object.auditKey ?? object.key),
                            }),
                            { status: raw.status, statusText: raw.statusText, headers: responseHeaders, contentLength },
                        );
                    }),
                );
            }),
        }),
}) {
    // --- [MODELS]

    static readonly UploadRequest = UploadRequest;
    static readonly Request = Request;
    static readonly Signed = Signed;
    static readonly awsEnvConfig = awsEnvConfig;

    // --- [OPERATIONS]

    static readonly encodePath = (segments: readonly string[]): string =>
        segments
            .map(encodeURIComponent)
            .join('/')
            .replaceAll(/[!'()*]/gu, (char) => `%${(char.codePointAt(0) ?? 0).toString(16).toUpperCase()}`);
    static readonly signExpiry = (key: string, expiresIn: Duration.Input = SIGN_EXPIRY.default, maximum: Duration.Duration = SIGN_EXPIRY.maximum) =>
        Effect.succeed(Duration.fromInputUnsafe(expiresIn)).pipe(
            Effect.filterOrFail(
                (duration) => Duration.isFinite(duration) && !Duration.isGreaterThan(duration, maximum),
                () => StorageError.of({ _tag: 'ExpiryOutOfRange' }, 'sign', key)(),
            ),
            Effect.map(Duration.max(SIGN_EXPIRY.minimum)),
        );
    static readonly preconditionFails = (current: Option.Option<Pick<ObjectInfo, 'etag'>>, { ifMatch, ifNoneMatch }: { readonly ifMatch?: string | undefined; readonly ifNoneMatch?: '*' | undefined }) =>
        (ifNoneMatch === '*' && Option.isSome(current)) || (ifMatch !== undefined && !Option.exists(current, ({ etag }) => ifMatch === '*' || etag === ifMatch));
    static readonly resolveRead = Effect.fnUntraced(function* (key: string, info: ObjectInfo, { range, ifMatch }: Parameters<Backend['get']>[1]) {
        const size = ByteSize.toNumberUnsafe(info.size);
        const served = Option.map(Option.fromUndefinedOr(range), ({ start, end = size - 1 }) => ({ start, end: Math.min(end, size - 1) }));
        yield* Effect.when(StorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(), Effect.succeed(ObjectStorage.preconditionFails(Option.some(info), { ifMatch })));
        yield* Effect.when(StorageError.of({ _tag: 'RangeNotSatisfiable' }, 'get', key)(), Effect.succeed(served.pipe(Option.exists(({ start }) => start >= size))));
        return { info: Option.match(served, { onNone: () => info, onSome: ({ start, end }) => ({ ...info, size: ByteSize.bytes(end - start + 1) }) }), range: served };
    });
    static readonly groupEntries = <A extends Pick<ObjectInfo, 'key'>>(items: Iterable<A>, { prefix = '', delimiter }: Parameters<Backend['list']>[0]) =>
        Array.dedupeAdjacentWith(
            Iterator.from(items)
                .filter(({ key }) => key.startsWith(prefix))
                .toArray()
                .toSorted(Order.mapInput(Order.String, ({ key }: A) => key))
                .map((info) => {
                    const cut = delimiter === undefined ? -1 : info.key.indexOf(delimiter, prefix.length);
                    return delimiter === undefined || cut === -1 ? { _tag: 'Object' as const, info } : { _tag: 'Prefix' as const, prefix: info.key.slice(0, cut + delimiter.length) };
                }),
            (left, right) => left._tag === 'Prefix' && right._tag === 'Prefix' && left.prefix === right.prefix,
        );
    static readonly sigV4 = (bucket: string, config: Effect.Success<typeof awsEnvConfig>) => {
        const signer = new AwsClient({
            accessKeyId: Redacted.value(config.accessKeyId),
            secretAccessKey: Redacted.value(config.secretAccessKey),
            service: 's3',
            region: config.region,
            ...Option.match(config.sessionToken, { onNone: () => ({}), onSome: (token) => ({ sessionToken: Redacted.value(token) }) }),
        });
        const stated = Option.getOrElse(config.publicEndpoint, () => config.endpoint);
        const endpoint: Effect.Effect<URL, StorageError> = Result.match(Url.fromString(stated), {
            onSuccess: Effect.succeed,
            onFailure: (cause) =>
                Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
                    Effect.map(Option.flatMap(HttpServerRequest.toURL)),
                    Effect.map(Option.flatMap((base) => Result.getSuccess(Url.fromString(stated, base)))),
                    Effect.flatMap(Effect.fromOption(() => StorageError.of({ _tag: 'Unavailable' }, 'endpoint')(cause))),
                ),
        });
        const sign: NonNullable<Backend['sign']> = Effect.fnUntraced(function* (target, options) {
            const expires = Math.floor(Duration.toSeconds(yield* ObjectStorage.signExpiry(target.key, options.expiresIn)));
            const created = { 'If-None-Match': '*' };
            const contentType = options.contentType === undefined ? {} : { 'Content-Type': options.contentType };
            const {
                query = {},
                headers = {},
                signed = {},
            }: { readonly query?: Record.ReadonlyRecord<string, string>; readonly headers?: Record.ReadonlyRecord<string, string>; readonly signed?: Record.ReadonlyRecord<string, string> } = Request.match(target, {
                GetObject: () => ({}),
                UploadPart: ({ uploadId, partNumber }) => ({ query: { partNumber: `${partNumber}`, uploadId } }),
                PutObject: () => ({
                    headers: { ...contentType, ...created },
                    signed: options.size === undefined ? {} : { 'Content-Length': `${ByteSize.toBigInt(options.size)}` },
                }),
                CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: created }),
                CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: contentType }),
                ListParts: ({ uploadId }) => ({ query: { uploadId } }),
                AbortMultipartUpload: ({ uploadId }) => ({ query: { uploadId } }),
            });
            const at = yield* endpoint;
            const encoded = ObjectStorage.encodePath([bucket, ...target.key.split('/')]);
            const location = pipe(new URL(at.origin), Url.setPathname(`${at.pathname.endsWith('/') ? at.pathname : `${at.pathname}/`}${encoded}`), Url.setUrlParams({ ...query, 'X-Amz-Expires': `${expires}` }));
            const { url } = yield* Effect.tryPromise({
                try: () => signer.sign(location, { method: target.method, headers: { ...headers, ...signed }, aws: { signQuery: true, allHeaders: true } }),
                catch: StorageError.of({ _tag: 'Unavailable' }, 'sign', target.key),
            });
            return Signed.make({ url, headers });
        });
        return { endpoint, sign } as const;
    };

    // --- [LAYERS]

    static readonly layer = <E = never, R = never>(build: Effect.Effect<Backend, E, R | Scope.Scope>) => build.pipe(Effect.flatMap(ObjectStorage.make), Layer.effect(ObjectStorage));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
