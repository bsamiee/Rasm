import { AwsClient } from 'aws4fetch';
import { ByteSize, Cause, Config, Context, type DateTime, Duration, Effect, Layer, Option, type Record, Redacted, Result, Schema, type Scope, Stream } from 'effect';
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
interface ByteRange {
    readonly start: number;
    readonly end?: number;
}
interface GetOptions {
    readonly range?: ByteRange;
    readonly ifMatch?: string;
}
interface PutOptions {
    readonly contentType?: string;
    readonly contentEncoding?: string;
    readonly cacheControl?: string;
    readonly ifNoneMatch?: '*';
    readonly ifMatch?: string;
    readonly metadata?: Record.ReadonlyRecord<string, string>;
}
interface CopyOptions {
    readonly contentType?: string;
    readonly ifNoneMatch?: '*';
    readonly metadata?: Record.ReadonlyRecord<string, string>;
}
interface ListOptions {
    readonly prefix?: string;
    readonly delimiter?: string;
    readonly limit?: number;
}
type ListEntry = { readonly _tag: 'Object'; readonly info: ObjectInfo } | { readonly _tag: 'Prefix'; readonly prefix: string };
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
    readonly get: (key: string, options?: GetOptions) => Effect.Effect<ObjectRead, StorageError>;
    readonly put: (key: string, body: ObjectBody, options?: PutOptions) => Effect.Effect<ObjectInfo, StorageError>;
    readonly delete: (key: string) => Effect.Effect<void, StorageError>;
    readonly deleteMany: (keys: readonly string[]) => Effect.Effect<void, StorageError>;
    readonly copy: (sourceKey: string, destinationKey: string, options?: CopyOptions) => Effect.Effect<ObjectInfo, StorageError>;
    readonly list: (options?: ListOptions) => Stream.Stream<ListEntry, StorageError>;
    readonly abortUpload?: (key: string, uploadId: string) => Effect.Effect<void, StorageError>;
    readonly sign?: (request: typeof Request.Type, options?: SignOptions) => Effect.Effect<Signed, StorageError>;
}
type AwsSigningConfig = Effect.Success<typeof awsEnvConfig>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPIRY = Duration.minutes(15);
const ENCODER = new TextEncoder();
const awsEnvConfig = Config.all({
    endpoint: Config.String('AWS_ENDPOINT_URL_S3'),
    publicEndpoint: Config.option(Config.String('S3_PUBLIC_ENDPOINT_URL')),
    region: Config.String('AWS_REGION'),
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
const Request = Schema.Union([Schema.Struct({ _tag: Schema.tagDefaultOmit('GetObject'), method: Schema.tag('GET'), key: Schema.String }), ...UploadRequest.members]).pipe(Schema.toTaggedUnion('_tag'));
class Signed extends Schema.Opaque<Signed>()(Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: (backend: Backend) =>
        Effect.succeed({
            endpoint: backend.endpoint ?? Effect.fail(StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider exposes no HTTP endpoint' }, operation: 'endpoint' })),
            head: backend.head,
            get: backend.get,
            put: backend.put,
            delete: backend.delete,
            deleteMany: backend.deleteMany,
            copy: backend.copy,
            list: backend.list,
            abortUpload: backend.abortUpload ?? ((key: string) => Effect.fail(StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider does not support S3 multipart abort' }, operation: 'abort', key }))),
            sign: backend.sign ?? ((target: typeof Request.Type) => Effect.fail(StorageError.of({ reason: { _tag: 'Unsupported', detail: 'provider does not support presigned URLs' }, operation: 'sign', key: target.key }))),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const headers = { get: (name: string) => Option.getOrNull(Headers.get(request.headers, name)) };
                const served = serveObjectRaw(backend.objects, {
                    ...options,
                    onError: (error, { operation, key }) => {
                        const op = operation === 'head' || operation === 'get' || operation === 'sign' ? operation : 'get';
                        StorageError.of({ reason: { _tag: 'Unavailable' }, operation: op, key, cause: error }).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>);
                    },
                });
                const raw = yield* Effect.promise((signal) => served({ method: request.method, headers, signal }, object));
                const responseHeaders = Headers.fromInput(raw.headers);
                if (raw.body === null) {
                    return HttpServerResponse.empty({ status: raw.status, statusText: raw.statusText, headers: responseHeaders });
                }
                if (ArrayBuffer.isView(raw.body)) {
                    return HttpServerResponse.uint8Array(raw.body, { status: raw.status, statusText: raw.statusText, headers: responseHeaders });
                }
                const { body } = raw;
                const lengthHeader = Option.getOrUndefined(Headers.get(responseHeaders, 'content-length'));
                const parsedLength = lengthHeader === undefined ? undefined : Number(lengthHeader);
                const contentLength = parsedLength !== undefined && Number.isFinite(parsedLength) ? parsedLength : undefined;
                return HttpServerResponse.stream(
                    Stream.fromReadableStream({
                        evaluate: () => body,
                        onError: (cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'get', key: object.key, cause }),
                    }),
                    { status: raw.status, statusText: raw.statusText, headers: responseHeaders, ...(contentLength === undefined ? {} : { contentLength }) },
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
            return Effect.succeed(new Uint8Array(body));
        }
        return collectBytes(body);
    };
    static readonly sigV4 = (bucket: string, config: AwsSigningConfig) => {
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
            onFailure: () =>
                Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
                    Effect.flatMap((request) => Effect.fromOption(Option.flatMap(request, (req) => Option.flatMap(HttpServerRequest.toURL(req), (base) => Result.getSuccess(Url.fromString(stated, base)))))),
                    Effect.mapError((cause) => StorageError.of({ reason: { _tag: 'Unavailable' }, operation: 'endpoint', cause })),
                ),
        });
        const sign = Effect.fnUntraced(function* (target: typeof Request.Type, options: SignOptions = {}) {
            const expires = Math.max(1, Math.floor(Duration.toSeconds(options.expiresIn === undefined ? DEFAULT_EXPIRY : Duration.fromInputUnsafe(options.expiresIn))));
            const created = { 'If-None-Match': '*' };
            const added: { readonly query?: Record.ReadonlyRecord<string, string>; readonly headers?: Record.ReadonlyRecord<string, string>; readonly signed?: Record.ReadonlyRecord<string, string> } = Request.match(target, {
                GetObject: () => ({}),
                UploadPart: ({ uploadId, partNumber }) => ({ query: { partNumber: `${partNumber}`, uploadId } }),
                PutObject: () => ({
                    headers: { ...(options.contentType === undefined ? {} : { 'Content-Type': options.contentType }), ...created },
                    signed: options.size === undefined ? {} : { 'Content-Length': `${ByteSize.toNumberUnsafe(options.size)}` },
                }),
                CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: created }),
                CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: options.contentType === undefined ? {} : { 'Content-Type': options.contentType } }),
                ListParts: ({ uploadId }) => ({ query: { uploadId } }),
                AbortMultipartUpload: ({ uploadId }) => ({ query: { uploadId } }),
            });
            const { query = {}, headers = {}, signed = {} } = added;
            const at = yield* endpoint;
            const encoded = [bucket, ...target.key.split('/')].map(encodeURIComponent).join('/');
            const base = new URL(at.pathname.endsWith('/') ? at.pathname : `${at.pathname}/`, at.origin);
            const location = Url.setUrlParams(new URL(encoded, base), { ...query, 'X-Amz-Expires': `${expires}` });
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

const collectBytes = (stream: Stream.Stream<Uint8Array, StorageError>): Effect.Effect<Uint8Array<ArrayBuffer>, StorageError> =>
    Stream.runCollect(stream).pipe(
        Effect.map((chunks) => {
            const total = chunks.reduce((sum, chunk) => sum + chunk.byteLength, 0);
            const combined = new Uint8Array(total);
            chunks.reduce((offset, chunk) => {
                combined.set(chunk, offset);
                return offset + chunk.byteLength;
            }, 0);
            return combined;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
