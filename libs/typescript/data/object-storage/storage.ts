import { AwsClient } from 'aws4fetch';
import { ByteSize, Cause, Config, Context, type DateTime, Duration, Effect, Layer, Option, pipe, Predicate, type Record, Redacted, Result, Schema, type Scope, Stream } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse, Url } from 'effect/http';
import type { ObjectStore } from 'partial-content';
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

const SIGV4_EXPIRY = { minimum: Duration.seconds(1), maximum: Duration.days(7) } as const;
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
    make: ({ objects, endpoint, abortUpload, sign, ...operations }: Backend) =>
        Effect.succeed({
            ...operations,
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
            const expires = Math.floor(Duration.toSeconds(Duration.clamp(Duration.fromInputUnsafe(options.expiresIn ?? Duration.minutes(15)), SIGV4_EXPIRY)));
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
            const encoded = [bucket, ...target.key.split('/')].map((segment) => encodeURIComponent(segment).replaceAll(/[!'()*]/gu, (char) => `%${(char.codePointAt(0) ?? 0).toString(16).toUpperCase()}`)).join('/');
            const location = pipe(new URL(at.origin), Url.setPathname(`${at.pathname.endsWith('/') ? at.pathname : `${at.pathname}/`}${encoded}`), Url.setUrlParams({ ...query, 'X-Amz-Expires': `${expires}` }));
            const { url } = yield* Effect.tryPromise({
                try: () => signer.sign(location, { method: target.method, headers: { ...headers, ...signed }, aws: { signQuery: true, allHeaders: true } }),
                catch: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'sign', key: target.key, cause }),
            });
            return Signed.make({ url, headers });
        });
        return { endpoint, sign } as const;
    };
    static readonly layer = <E = never, R = never>(build: Effect.Effect<Backend, E, R | Scope.Scope>) => Layer.effect(ObjectStorage, Effect.flatMap(build, ObjectStorage.make));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
