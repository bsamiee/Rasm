import { Array, Bytes, ByteSize, Config, Context, DateTime, Effect, Exit, Layer, Option, Predicate, Record, Stream, UndefinedOr } from 'effect';
import { r2Store } from 'partial-content/r2';
import { StorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface R2Config {
    readonly bucket: R2Bucket;
    readonly name: string;
    readonly signing?: Config.Success<typeof ObjectStorage.awsEnvConfig> | undefined;
}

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
    ObjectStorage.make({
        objects: r2Store({ bucket, reservedPrefix: '' }),
        ...UndefinedOr.map(signing, (config) => ObjectStorage.sigV4(name, config)),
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
            const { info } = yield* ObjectStorage.resolveRead(toObjectInfo(object), { range }).pipe(Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => object.body.cancel(), catch: fail('get', key) }))));
            return { info, stream: Stream.fromReadableStream<Uint8Array, StorageError>({ evaluate: () => object.body, onError: fail('get', key) }) };
        }),
        put: (key, stream, options) => {
            const headers = toHeaders({ 'content-type': options.contentType, 'content-encoding': options.contentEncoding, 'cache-control': options.cacheControl, 'if-match': options.ifMatch, 'if-none-match': options.ifNoneMatch });
            const partSize = ByteSize.toNumberUnsafe(ObjectStorage.multipart.partSize);
            return Option.match(Option.fromUndefinedOr(options.size), {
                onSome: (size) =>
                    Effect.tryPromise({ try: (signal) => bucket.put(key, Stream.toReadableStreamWith(stream, Context.empty(), { signal }).pipeThrough(new FixedLengthStream(ByteSize.toBigInt(size))), { httpMetadata: headers, onlyIf: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }).pipe(
                        Effect.flatMap((stored) => Effect.fromOption(Option.map(Option.fromNullOr(stored), toObjectInfo), StorageError.of({ _tag: 'PreconditionFailed' }, 'put', key))),
                    ),
                onNone: () =>
                    options.ifMatch === undefined && options.ifNoneMatch === undefined
                        ? Effect.gen(function* () {
                              const upload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => bucket.createMultipartUpload(key, { httpMetadata: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }), (opened, exit) =>
                                  Effect.tryPromise({ try: () => opened.abort(), catch: fail('abort', key) }).pipe(Effect.ignore, Effect.when(Effect.succeed(Exit.isFailure(exit)))),
                              );
                              const parts = yield* stream.pipe(
                                  Stream.mapAccum(
                                      () => ({ pending: Array.empty<Uint8Array>(), held: 0, parts: 0 }),
                                      ({ pending, held, parts: emitted }, piece) => {
                                          const queued = [...pending, piece];
                                          const total = held + piece.byteLength;
                                          const count = Math.floor(total / partSize);
                                          if (count === 0) {
                                              return [{ pending: queued, held: total, parts: emitted }, []];
                                          }
                                          const joined = Bytes.concat(queued);
                                          return [{ pending: [joined.subarray(count * partSize)], held: total - count * partSize, parts: emitted + count }, Array.makeBy(count, (index) => joined.subarray(index * partSize, (index + 1) * partSize))];
                                      },
                                      { onHalt: ({ pending, held, parts: emitted }) => (held > 0 || emitted === 0 ? [Bytes.concat(pending)] : []) },
                                  ),
                                  Stream.mapEffect((part, index) => Effect.tryPromise({ try: () => upload.uploadPart(index + 1, part), catch: fail('put', key) })),
                                  Stream.runCollect,
                              );
                              return toObjectInfo(yield* Effect.tryPromise({ try: () => upload.complete([...parts]), catch: fail('put', key) }));
                          }).pipe(Effect.scoped)
                        : StorageError.of({ _tag: 'Unsupported' }, 'put', key)(),
            });
        },
        delete: (key) => Effect.tryPromise({ try: () => bucket.delete(key), catch: fail('delete', key) }),
        deleteMany: (keys) => Effect.forEach(Array.chunksOf(keys, MAX_KEYS), (chunk) => Effect.tryPromise({ try: () => bucket.delete([...chunk]), catch: fail('delete') }), { discard: true }),
        list: ({ prefix, delimiter, limit }) =>
            Stream.paginate(undefined, (cursor: string | undefined) =>
                Effect.tryPromise({
                    try: () => bucket.list({ include: ['httpMetadata', 'customMetadata'], limit: Math.min(limit, MAX_KEYS), ...Record.filter({ prefix, delimiter, cursor }, Predicate.isString) }),
                    catch: fail('list', prefix),
                }).pipe(Effect.map((page) => [[...page.objects.map(toObjectInfo), ...page.delimitedPrefixes], page.truncated ? Option.some(page.cursor) : Option.none()] as const)),
            ),
        abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: fail('abort', key) }).pipe(Effect.catchReason('StorageError', 'NotFound', () => Effect.void)),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = {
    layer: (config: R2Config) => Layer.effect(ObjectStorage, makeBackend(config)),
    layerConfig: (config: Config.Wrap<R2Config>) => Config.unwrap(config).pipe(Effect.flatMap(makeBackend), Layer.effect(ObjectStorage)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
