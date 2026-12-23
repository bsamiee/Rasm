import { Array, Bytes, ByteSize, Chunk, type Config, DateTime, Effect, Exit, Option, Predicate, Record, Stream, Tuple, UndefinedOr } from 'effect';
import { r2Store } from 'partial-content/r2';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';
import { Provider } from '#/providers/provider';
import { SigV4 } from '#/providers/sigv4';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_KEYS = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify({ '10007': 'NotFound', '10020': 'InvalidKey', '10024': 'NotFound', '10031': 'PreconditionFailed', '10039': 'RangeNotSatisfiable', '10058': 'Throttled' }, (cause) => ({ code: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? `${cause.code}` : undefined }));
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = Provider.layers(({ bucket, name, signing }: { readonly bucket: R2Bucket; readonly name: string; readonly signing?: Config.Success<typeof ObjectStorage.awsEnvConfig> | undefined }) =>
    ObjectStorage.make({
        objects: r2Store({ bucket, reservedPrefix: '' }),
        ...UndefinedOr.map(signing, (config) => SigV4.make(name, config)),
        head: (key) => Effect.tryPromise({ try: () => bucket.head(key), catch: fail('head', key) }).pipe(Effect.map((found) => Option.map(Option.fromNullOr(found), toObjectInfo))),
        get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
            const conditions = toHeaders({ range: UndefinedOr.map(range, Provider.rangeHeader), 'if-match': ifMatch });
            const object = yield* Effect.tryPromise({ try: () => bucket.get(key, { range: conditions, onlyIf: conditions }), catch: fail('get', key) }).pipe(
                Effect.flatMap((result) => Effect.fromOption(Option.fromNullOr(result), ObjectStorageError.of({ _tag: 'NotFound' }, 'get', key))),
                Effect.filterOrFail(
                    (candidate) => 'body' in candidate,
                    () => ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'get', key)(),
                ),
            );
            const { info } = yield* Provider.resolveRead(toObjectInfo(object), { range }).pipe(Effect.onError(() => Effect.ignore(Effect.tryPromise({ try: () => object.body.cancel(), catch: fail('get', key) }))));
            return { info, stream: Stream.fromReadableStream<Uint8Array, ObjectStorageError>({ evaluate: () => object.body, onError: fail('get', key) }) };
        }),
        put: Effect.fnUntraced(function* (key, stream, options) {
            const headers = toHeaders({ 'content-type': options.contentType, 'content-encoding': options.contentEncoding, 'cache-control': options.cacheControl, 'if-match': options.ifMatch, 'if-none-match': options.ifNoneMatch });
            const partSize = ByteSize.toNumberUnsafe(Presigned.multipart.partSize);
            const context = yield* Effect.context<never>();
            return yield* UndefinedOr.match(options.size, {
                onDefined: (size) =>
                    Effect.tryPromise({ try: (signal) => bucket.put(key, Stream.toReadableStreamWith(stream, context, { signal }).pipeThrough(new FixedLengthStream(ByteSize.toBigInt(size))), { httpMetadata: headers, onlyIf: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }).pipe(
                        Effect.flatMap((stored) => Effect.fromOption(Option.map(Option.fromNullOr(stored), toObjectInfo), ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'put', key))),
                    ),
                onUndefined: () =>
                    options.ifMatch === undefined && options.ifNoneMatch === undefined
                        ? Effect.gen(function* () {
                              const upload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => bucket.createMultipartUpload(key, { httpMetadata: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }), (opened, exit) =>
                                  Exit.isFailure(exit) ? Effect.tryPromise({ try: () => opened.abort(), catch: fail('abort', key) }).pipe(Effect.ignore) : Effect.void,
                              );
                              const parts = yield* stream.pipe(
                                  Stream.filter(({ byteLength }) => byteLength > 0),
                                  Stream.mapAccum(
                                      () => ({ pending: Chunk.empty<Uint8Array>(), bytes: 0 }),
                                      ({ pending, bytes }, piece) => {
                                          const queued = Chunk.append(pending, piece);
                                          const total = bytes + piece.byteLength;
                                          const count = Math.floor(total / partSize);
                                          return count === 0
                                              ? Tuple.make({ pending: queued, bytes: total }, Array.empty<Uint8Array<ArrayBuffer>>())
                                              : queued.pipe(Chunk.toReadonlyArray, Bytes.concat, (joined) => {
                                                    const tail = joined.slice(count * partSize);
                                                    return Tuple.make(
                                                        { pending: Chunk.of(tail), bytes: tail.byteLength },
                                                        Array.makeBy(count, (index) => joined.subarray(index * partSize, (index + 1) * partSize)),
                                                    );
                                                });
                                      },
                                      { onHalt: ({ pending, bytes }) => (bytes > 0 ? [pending.pipe(Chunk.toReadonlyArray, Bytes.concat)] : []) },
                                  ),
                                  Stream.orElseIfEmpty(() => Stream.make(new Uint8Array(0))),
                                  Stream.mapEffect((part, index) => Effect.tryPromise({ try: () => upload.uploadPart(index + 1, part), catch: fail('put', key) })),
                                  Stream.runCollect,
                              );
                              return toObjectInfo(yield* Effect.tryPromise({ try: () => upload.complete([...parts]), catch: fail('put', key) }));
                          }).pipe(Effect.scoped)
                        : ObjectStorageError.of({ _tag: 'Unsupported' }, 'put', key)(),
            });
        }),
        delete: (key) => Effect.tryPromise({ try: () => bucket.delete(key), catch: fail('delete', key) }),
        deleteMany: (keys) => Effect.forEach(Array.chunksOf(keys, MAX_KEYS), (chunk) => Effect.tryPromise({ try: () => bucket.delete([...chunk]), catch: fail('delete') }), { discard: true }),
        list: ({ prefix, delimiter, limit }) =>
            Stream.paginate(undefined, (cursor: string | undefined) =>
                Effect.tryPromise({ try: () => bucket.list({ include: ['httpMetadata', 'customMetadata'], limit: Math.min(limit, MAX_KEYS), ...Record.filter({ prefix, delimiter, cursor }, Predicate.isString) }), catch: fail('list', prefix) }).pipe(
                    Effect.map((page) => [[...page.objects.map(toObjectInfo), ...page.delimitedPrefixes], page.truncated ? Option.some(page.cursor) : Option.none()] as const),
                ),
            ),
        abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: fail('abort', key) }).pipe(Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.void)),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
