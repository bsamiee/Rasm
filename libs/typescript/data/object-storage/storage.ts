import { AwsClient } from 'aws4fetch';
import { Array, ByteSize, Cause, Config, Context, type DateTime, Duration, Effect, Layer, Option, Order, pipe, Predicate, type Record, Redacted, Result, Schema, type Scope, Stream } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import { type ObjectStore, parseRetryAfterSeconds } from 'partial-content';
import { type ServeContext, type ServeObjectOptions, serveObjectRaw } from 'partial-content/web';
import { StorageError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface ObjectInfo {
    readonly key: string;
    readonly size: ByteSize.ByteSize;
    readonly contentType?: string;
    readonly etag?: string;
    readonly lastModified?: DateTime.Utc;
    readonly contentEncoding?: string;
    readonly digest?: string;
    readonly metadata?: Record.ReadonlyRecord<string, string>;
}
type ObjectBody = Uint8Array | string | Stream.Stream<Uint8Array, StorageError>;
interface ObjectRead {
    readonly info: ObjectInfo;
    readonly stream: Stream.Stream<Uint8Array, StorageError>;
    readonly bytes: Effect.Effect<Uint8Array<ArrayBuffer>, StorageError>;
}
interface SignOptions {
    readonly expiresIn?: Duration.Input;
    readonly size?: ByteSize.ByteSize;
    readonly contentType?: string;
}
interface Backend {
    readonly objects: ObjectStore;
    readonly endpoint?: Effect.Effect<URL, StorageError>;
    readonly head: (key: string) => Effect.Effect<Option.Option<ObjectInfo>, StorageError>;
    readonly get: (key: string, options?: { readonly range?: { readonly start: number; readonly end?: number }; readonly ifMatch?: string }) => Effect.Effect<ObjectRead, StorageError>;
    readonly put: (key: string, body: ObjectBody, options?: { readonly contentType?: string; readonly contentEncoding?: string; readonly cacheControl?: string; readonly ifNoneMatch?: '*'; readonly ifMatch?: string; readonly metadata?: Record.ReadonlyRecord<string, string> }) => Effect.Effect<ObjectInfo, StorageError>;
    readonly delete: (key: string) => Effect.Effect<void, StorageError>;
    readonly deleteMany: (keys: readonly string[]) => Effect.Effect<void, StorageError>;
    readonly copy: (sourceKey: string, destinationKey: string, options?: { readonly contentType?: string; readonly ifNoneMatch?: '*'; readonly metadata?: Record.ReadonlyRecord<string, string> }) => Effect.Effect<ObjectInfo, StorageError>;
    readonly list: (options?: { readonly prefix?: string; readonly delimiter?: string; readonly limit?: number }) => Stream.Stream<{ readonly _tag: 'Object'; readonly info: ObjectInfo } | { readonly _tag: 'Prefix'; readonly prefix: string }, StorageError>;
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<void, StorageError>;
    readonly sign?: (request: typeof Request.Type, options?: SignOptions) => Effect.Effect<Signed, StorageError>;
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
class Signed extends Schema.Opaque<Signed>()(Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: ({ objects, endpoint, abortUpload, sign, get, put, list, ...operations }: Backend) =>
        Effect.succeed({
            ...operations,
            get: (key: string, options?: Parameters<Backend['get']>[1]) => {
                if (options?.range !== undefined && !isValidRange(options.range)) {
                    return StorageError.of({ reason: { _tag: 'Unsupported', detail: `invalid range ${options.range.start}-${options.range.end ?? ''}` }, operation: 'get', key });
                }
                return get(key, options);
            },
            put: (key: string, body: ObjectBody, options?: Parameters<Backend['put']>[2]) => (options?.ifMatch !== undefined && options.ifNoneMatch === '*' ? StorageError.of({ reason: { _tag: 'PreconditionFailed' }, operation: 'put', key }) : put(key, body, options)),
            list: (options: Parameters<Backend['list']>[0] = {}) => {
                const limit = options.limit === undefined || options.limit === Number.POSITIVE_INFINITY ? undefined : Math.floor(options.limit);
                if (limit !== undefined && !(limit > 0)) {
                    return Stream.empty;
                }
                const entries = list({
                    ...(options.prefix !== undefined && options.prefix.length > 0 ? { prefix: options.prefix } : {}),
                    ...(options.delimiter !== undefined && options.delimiter.length > 0 ? { delimiter: options.delimiter } : {}),
                    ...(limit === undefined ? {} : { limit }),
                });
                return limit === undefined ? entries : Stream.take(entries, limit);
            },
            endpoint: endpoint ?? StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider exposes no HTTP endpoint' }, operation: 'endpoint' }),
            abortUpload: abortUpload ?? ((key: string) => StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider does not support S3 multipart abort' }, operation: 'abort', key })),
            sign: sign ?? ((target: typeof Request.Type) => StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider does not support presigned URLs' }, operation: 'sign', key: target.key })),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const requestSignal = Predicate.hasProperty(request.source, 'signal') && request.source.signal instanceof AbortSignal ? request.source.signal : undefined;
                const served = serveObjectRaw(objects, {
                    ...options,
                    onError: (error, { operation, key }) => {
                        StorageError.of({ reason: { _tag: 'Unavailable' }, operation: Schema.is(StorageError.Operation)(operation) ? operation : 'get', key, cause: error }).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>);
                    },
                });
                const raw = yield* Effect.promise((signal) => served({ method: request.method, headers: { get: (name) => Option.getOrNull(Headers.get(request.headers, name)) }, signal: requestSignal === undefined ? signal : AbortSignal.any([signal, requestSignal]) }, object));
                const responseHeaders = Headers.fromInput(raw.headers);
                if (raw.body === null) {
                    return HttpServerResponse.empty({ status: raw.status, statusText: raw.statusText, headers: responseHeaders });
                }
                if (ArrayBuffer.isView(raw.body)) {
                    return HttpServerResponse.uint8Array(raw.body, { status: raw.status, statusText: raw.statusText, headers: responseHeaders });
                }
                const { body } = raw;
                const contentLength = Headers.get(responseHeaders, 'content-length').pipe(
                    Option.filter((value) => /^\d+$/u.test(value)),
                    Option.map(Number),
                    Option.filter(Number.isSafeInteger),
                    Option.getOrUndefined,
                );
                return HttpServerResponse.stream(
                    Stream.fromReadableStream({
                        evaluate: () => body,
                        onError: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'get', key: object.auditKey ?? object.key, cause }),
                    }),
                    { status: raw.status, statusText: raw.statusText, headers: responseHeaders, contentLength },
                );
            }),
        }),
}) {
    static readonly UploadRequest = UploadRequest;
    static readonly Request = Request;
    static readonly Signed = Signed;
    static readonly awsEnvConfig = awsEnvConfig;
    static readonly read = (info: ObjectInfo, stream: Stream.Stream<Uint8Array, StorageError>): ObjectRead => ({ info, stream, bytes: collectBytes(stream) });
    static readonly toBytes = (body: ObjectBody): Effect.Effect<Uint8Array<ArrayBuffer>, StorageError> => {
        if (typeof body === 'string') {
            return Effect.succeed(ENCODER.encode(body));
        }
        if (ArrayBuffer.isView(body)) {
            return Effect.succeed(toArrayBufferBytes(body));
        }
        return collectBytes(body);
    };
    static readonly encodePath = (segments: readonly string[]): string =>
        segments
            .map(encodeURIComponent)
            .join('/')
            .replaceAll(/[!'()*]/gu, (char) => `%${(char.codePointAt(0) ?? 0).toString(16).toUpperCase()}`);
    static readonly retryAfter = (value: unknown): Option.Option<Duration.Duration> => Option.map(Option.fromUndefinedOr(parseRetryAfterSeconds(value, { allowHttpDate: true })), Duration.seconds);
    static readonly signExpiry = (key: string, expiresIn?: Duration.Input, maximum: Duration.Duration = SIGN_EXPIRY.maximum): Effect.Effect<Duration.Duration, StorageError> => {
        const duration = expiresIn === undefined ? SIGN_EXPIRY.default : Duration.fromInputUnsafe(expiresIn);
        if (!Duration.isFinite(duration) || Duration.isGreaterThan(duration, maximum)) {
            return StorageError.of({ reason: { _tag: 'Unsupported', detail: Duration.isFinite(duration) ? `signed URL expiry exceeds ${Duration.format(maximum)}` : 'signed URL expiry must be finite' }, operation: 'sign', key });
        }
        return duration.pipe(Duration.max(SIGN_EXPIRY.minimum), Effect.succeed);
    };
    static readonly clampRange = (key: string, range: { readonly start: number; readonly end?: number }, totalSize: ByteSize.ByteSize): Effect.Effect<{ readonly start: number; readonly end: number; readonly length: number }, StorageError> => {
        if (!isValidRange(range)) {
            return StorageError.of({ reason: { _tag: 'Unsupported', detail: `invalid range ${range.start}-${range.end ?? ''}` }, operation: 'get', key });
        }
        const size = ByteSize.toNumberUnsafe(totalSize);
        if (range.start >= size) {
            return StorageError.of({ reason: { _tag: 'Unsupported', detail: `range ${range.start}-${range.end ?? ''} is unsatisfiable for ${size} bytes` }, operation: 'get', key });
        }
        const end = Math.min(range.end ?? size - 1, size - 1);
        return Effect.succeed({ start: range.start, end, length: end - range.start + 1 });
    };
    static readonly groupEntries = <A>(items: Iterable<A>, keyOf: (item: A) => string, options: { readonly prefix?: string | undefined; readonly delimiter?: string | undefined } = {}): readonly ({ readonly _tag: 'Object'; readonly item: A } | { readonly _tag: 'Prefix'; readonly prefix: string })[] => {
        const prefix = options.prefix ?? '';
        const delimiter = options.delimiter !== undefined && options.delimiter.length > 0 ? options.delimiter : undefined;
        const mapped = Iterator.from(items)
            .filter((item) => keyOf(item).startsWith(prefix))
            .toArray()
            .toSorted((left, right) => Order.String(keyOf(left), keyOf(right)))
            .map((item) => {
                const key = keyOf(item);
                const cut = delimiter === undefined ? -1 : key.indexOf(delimiter, prefix.length);
                return delimiter === undefined || cut === -1 ? { _tag: 'Object' as const, item } : { _tag: 'Prefix' as const, prefix: key.slice(0, cut + delimiter.length) };
            });
        return Array.dedupeAdjacentWith(mapped, (left, right) => left._tag === 'Prefix' && right._tag === 'Prefix' && left.prefix === right.prefix);
    };
    static readonly sigV4 = (bucket: string, config: Effect.Success<typeof awsEnvConfig>) => {
        const signer = new AwsClient({
            accessKeyId: Redacted.value(config.accessKeyId),
            secretAccessKey: Redacted.value(config.secretAccessKey),
            service: 's3',
            region: config.region,
            ...(Option.isSome(config.sessionToken) ? { sessionToken: Redacted.value(config.sessionToken.value) } : {}),
        });
        const stated = Option.getOrElse(config.publicEndpoint, () => config.endpoint);
        const endpoint: Effect.Effect<URL, StorageError> = Result.match(Url.fromString(stated), {
            onSuccess: Effect.succeed,
            onFailure: (cause) =>
                Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
                    Effect.map(Option.flatMap(HttpServerRequest.toURL)),
                    Effect.map(Option.flatMap((base) => Result.getSuccess(Url.fromString(stated, base)))),
                    Effect.flatMap(Effect.fromOption(() => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'endpoint', cause }))),
                ),
        });
        const sign = Effect.fnUntraced(function* (target: typeof Request.Type, options: SignOptions = {}) {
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
                catch: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'sign', key: target.key, cause }),
            });
            return Signed.make({ url, headers });
        });
        return { endpoint, sign } as const;
    };
    static readonly layer = <E = never, R = never>(build: Effect.Effect<Backend, E, R | Scope.Scope>) => build.pipe(Effect.flatMap(ObjectStorage.make), Layer.effect(ObjectStorage));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValidRange = ({ start, end }: { readonly start: number; readonly end?: number }) => Number.isSafeInteger(start) && start >= 0 && (end === undefined || (Number.isSafeInteger(end) && end >= start));
const isArrayBufferBytes = (bytes: Uint8Array): bytes is Uint8Array<ArrayBuffer> => bytes.buffer[Symbol.toStringTag] === 'ArrayBuffer';
const toArrayBufferBytes = (bytes: Uint8Array): Uint8Array<ArrayBuffer> => (isArrayBufferBytes(bytes) ? bytes : new Uint8Array(bytes));
const collectBytes = (stream: Stream.Stream<Uint8Array, StorageError>): Effect.Effect<Uint8Array<ArrayBuffer>, StorageError> =>
    Stream.runCollect(stream).pipe(
        Effect.map((chunks) => {
            const [first, second] = chunks;
            if (first === undefined) {
                return new Uint8Array(0);
            }
            if (second === undefined) {
                return toArrayBufferBytes(first);
            }
            const combined = new Uint8Array(chunks.reduce((sum, chunk) => sum + chunk.byteLength, 0));
            chunks.reduce((offset, chunk) => {
                combined.set(chunk, offset);
                return offset + chunk.byteLength;
            }, 0);
            return combined;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
