import { AwsClient } from 'aws4fetch';
import { ByteSize, Cause, Config, Context, Effect, Layer, Option, Redacted, Schema, type Scope } from 'effect';
import { Headers, HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { ObjectStore } from 'partial-content';
import { type ServeContext, type ServeObjectOptions, serveObject } from 'partial-content/web';

// --- [TYPES] ---------------------------------------------------------------------------

type BackendFactory = (
    config: Omit<Effect.Success<typeof access>, 'published'> & { readonly run: typeof run },
) => Effect.Effect<
    {
        readonly objects: ObjectStore;
        readonly stat: (key: string) => Effect.Effect<Option.Option<{ readonly size: ByteSize.ByteSize; readonly mime: string | undefined }>, Cause.UnknownError>;
        readonly abort: (key: string, uploadId: string) => Effect.Effect<unknown, Cause.UnknownError>;
        readonly delete: (key: string) => Effect.Effect<unknown, Cause.UnknownError>;
    },
    never,
    Scope.Scope
>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const access = Config.all({
    endpoint: Config.String('AWS_ENDPOINT_URL_S3'),
    published: Config.option(Config.String('S3_PUBLIC_ENDPOINT_URL')),
    region: Config.String('AWS_REGION'),
    accessKeyId: Config.Redacted('AWS_ACCESS_KEY_ID'),
    secretAccessKey: Config.Redacted('AWS_SECRET_ACCESS_KEY'),
});

// --- [MODELS] --------------------------------------------------------------------------

const Request = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('UploadPart'), method: Schema.tag('PUT'), key: Schema.String, uploadId: Schema.String, partNumber: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 10_000 })) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('PutObject'), method: Schema.tag('PUT'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CompleteMultipartUpload'), method: Schema.tag('POST'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('CreateMultipartUpload'), method: Schema.tag('POST'), key: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('ListParts'), method: Schema.tag('GET'), key: Schema.String, uploadId: Schema.String }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('AbortMultipartUpload'), method: Schema.tag('DELETE'), key: Schema.String, uploadId: Schema.String }),
]).pipe(Schema.toTaggedUnion('_tag'));

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectStorage extends Context.Service<ObjectStorage>()('@rasm/object-storage/storage/ObjectStorage', {
    make: Effect.fnUntraced(function* (bucket: string, build: BackendFactory) {
        const { endpoint, published, region, accessKeyId, secretAccessKey } = yield* access;
        const held = yield* build({ endpoint, region, accessKeyId, secretAccessKey, run });
        const signer = new AwsClient({ accessKeyId: Redacted.value(accessKeyId), secretAccessKey: Redacted.value(secretAccessKey), service: 's3', region });
        const stated = Option.getOrElse(published, () => endpoint);
        const resolved = Option.match(Option.fromNullOr(URL.parse(stated)), {
            onSome: Effect.succeed,
            onNone: () =>
                Effect.serviceOption(HttpServerRequest.HttpServerRequest).pipe(
                    Effect.flatMap((request) => Effect.fromOption(Option.flatMapNullishOr(Option.flatMap(request, HttpServerRequest.toURL), (base) => URL.parse(stated, base)))),
                    Effect.mapError((cause) => new Cause.UnknownError(cause, `endpoint ${stated}`)),
                ),
        });
        return {
            endpoint: resolved,
            stat: held.stat,
            remove: (key: string, uploadId: Option.Option<string>) => Effect.transposeOption(Option.map(uploadId, (id) => held.abort(key, id))).pipe(Effect.andThen(held.delete(key)), Effect.asVoid),
            sign: Effect.fnUntraced(function* (target: typeof Request.Type, { size, mime }: { readonly size: ByteSize.ByteSize; readonly mime: string }) {
                const created = { 'If-None-Match': '*' };
                const added: { readonly query?: Record<string, string>; readonly headers?: Record<string, string>; readonly signed?: Record<string, string> } = Request.matchOrElse(
                    target,
                    {
                        UploadPart: ({ uploadId, partNumber }) => ({ query: { partNumber: `${partNumber}`, uploadId } }),
                        PutObject: () => ({ headers: { 'Content-Type': mime, ...created }, signed: { 'Content-Length': `${ByteSize.toNumberUnsafe(size)}` } }),
                        CompleteMultipartUpload: ({ uploadId }) => ({ query: { uploadId }, headers: created }),
                        CreateMultipartUpload: () => ({ query: { uploads: '' }, headers: { 'Content-Type': mime } }),
                    },
                    ({ uploadId }) => ({ query: { uploadId } }),
                );
                const { query, headers = {}, signed = {} } = added;
                const at = yield* resolved;
                const encoded = [bucket, ...target.key.split('/')].map(encodeURIComponent).join('/');
                const location = new URL(`${encoded}${query === undefined ? '' : `?${new URLSearchParams(query).toString()}`}`, new URL(at.pathname.endsWith('/') ? at.pathname : `${at.pathname}/`, at.origin));
                const { url } = yield* run(target.key, () => signer.sign(location, { method: target.method, headers: { ...headers, ...signed }, aws: { signQuery: true, allHeaders: true } }));
                return { url, headers };
            }),
            serve: Effect.fn('ObjectStorage.serve')(function* (object: ServeContext, options: Omit<ServeObjectOptions, 'onError'> = {}) {
                const [request, context] = yield* Effect.all([HttpServerRequest.HttpServerRequest, Effect.context<never>()]);
                const headers = { get: (name: string) => Option.getOrNull(Headers.get(request.headers, name)) };
                const served = serveObject(held.objects, { ...options, onError: (error, { operation, key }) => new Cause.UnknownError(error, `${operation} ${key}`).pipe(Cause.fail, Effect.logError, Effect.runSyncWith(context)<void, never>) });
                return HttpServerResponse.fromWeb(yield* Effect.promise((signal) => served({ method: request.method, headers, signal }, object)));
            }),
        };
    }),
}) {
    static readonly Request = Request;
    static readonly Signed = Schema.Struct({ url: Schema.String, headers: Schema.Record(Schema.String, Schema.String) });
    static readonly layer = (bucket: string, build: BackendFactory) => Layer.effect(ObjectStorage, ObjectStorage.make(bucket, build));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = <A>(key: string, send: (signal: AbortSignal) => Promise<A>) => Effect.tryPromise({ try: send, catch: (cause) => new Cause.UnknownError(cause, key) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectStorage };
