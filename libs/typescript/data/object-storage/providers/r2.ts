import { Array, ByteSize, Config, DateTime, Effect, Option, Predicate, Record, Stream, UndefinedOr } from 'effect';
import { r2Store } from 'partial-content/r2';
import { StorageError } from '#/error';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface R2Config {
    readonly bucket: R2Bucket;
    readonly name: string;
    readonly signing?: Effect.Success<typeof ObjectStorage.awsEnvConfig> | undefined;
}
type Backend = Effect.Success<Parameters<typeof ObjectStorage.layer>[0]>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_KEYS = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = StorageError.classify({ '10007': 'NotFound', '10020': 'InvalidKey', '10024': 'NotFound', '10031': 'PreconditionFailed', '10039': 'RangeNotSatisfiable', '10058': 'Throttled' }, (cause) => ({ code: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? `${cause.code}` : undefined }));
const toObjectInfo = (object: R2Object) => ({
    key: object.key,
    size: ByteSize.bytes(object.size),
    contentType: object.httpMetadata?.contentType,
    etag: object.httpEtag,
    lastModified: Option.getOrUndefined(DateTime.make(object.uploaded)),
    contentEncoding: object.httpMetadata?.contentEncoding,
    digest: UndefinedOr.map(object.checksums.sha256, (sha256) => new Uint8Array(sha256).toBase64()),
    metadata: object.customMetadata,
});
const toHeaders = (fields: Record.ReadonlyRecord<string, unknown>) => new Headers(Record.filter(fields, Predicate.isString));
const makeBackend = ({ bucket, name, signing }: R2Config) =>
    ({
        objects: r2Store({ bucket, reservedPrefix: '' }),
        ...(signing === undefined ? {} : ObjectStorage.sigV4(name, signing)),
        head: (key) => Effect.tryPromise({ try: () => bucket.head(key), catch: fail('head', key) }).pipe(Effect.map((found) => Option.map(Option.fromNullOr(found), toObjectInfo))),
        get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
            const conditions = toHeaders({ range: UndefinedOr.map(range, ({ start, end }) => `bytes=${start}-${end ?? ''}`), 'if-match': ifMatch });
            const object = yield* Effect.tryPromise({ try: () => bucket.get(key, { range: conditions, onlyIf: conditions }), catch: fail('get', key) }).pipe(
                Effect.flatMap((result) => Effect.fromOption(Option.fromNullOr(result), StorageError.of({ _tag: 'NotFound' }, 'get', key))),
                Effect.filterOrFail(
                    (candidate): candidate is R2ObjectBody => 'body' in candidate,
                    () => StorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(),
                ),
            );
            const { info } = yield* ObjectStorage.resolveRead(key, toObjectInfo(object), { range }).pipe(Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => object.body.cancel(), catch: fail('get', key) }))));
            return { info, stream: Stream.fromReadableStream<Uint8Array, StorageError>({ evaluate: () => object.body, onError: fail('get', key) }) };
        }),
        put: (key, bytes, options) => {
            const headers = toHeaders({ 'content-type': options.contentType, 'content-encoding': options.contentEncoding, 'cache-control': options.cacheControl, 'if-match': options.ifMatch, 'if-none-match': options.ifNoneMatch });
            return Effect.tryPromise({ try: () => bucket.put(key, bytes, { httpMetadata: headers, onlyIf: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }).pipe(
                Effect.flatMap((stored) => Effect.fromOption(Option.map(Option.fromNullOr(stored), toObjectInfo), StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key))),
            );
        },
        delete: (key) => Effect.tryPromise({ try: () => bucket.delete(key), catch: fail('delete', key) }),
        deleteMany: (keys) => Effect.forEach(Array.chunksOf(keys, MAX_KEYS), (chunk) => Effect.tryPromise({ try: () => bucket.delete([...chunk]), catch: fail('delete') }), { discard: true }),
        list: ({ prefix, delimiter, limit }) =>
            Stream.paginate(undefined, (cursor: string | undefined) =>
                Effect.tryPromise({
                    try: () => bucket.list({ include: ['httpMetadata', 'customMetadata'], limit: Math.min(limit, MAX_KEYS), ...Record.filter({ prefix, delimiter, cursor }, Predicate.isString) }),
                    catch: fail('list', prefix),
                }).pipe(Effect.map((page) => [[...page.objects.map((object) => ({ _tag: 'Object' as const, info: toObjectInfo(object) })), ...page.delimitedPrefixes.map((entry) => ({ _tag: 'Prefix' as const, prefix: entry }))], page.truncated ? Option.some(page.cursor) : Option.none()] as const)),
            ),
        abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: fail('abort', key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.void)),
    }) satisfies Backend;

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = {
    layer: (config: R2Config) => ObjectStorage.layer(Effect.sync(() => makeBackend(config))),
    layerConfig: (config: Config.Wrap<R2Config>) => ObjectStorage.layer(Config.unwrap(config).pipe(Effect.map(makeBackend))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
