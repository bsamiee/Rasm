import { Array, Bytes, ByteSize, type Config, DateTime, Effect, Exit, Option, Predicate, Record, Stream, Tuple, UndefinedOr } from 'effect';
import { r2Store } from 'partial-content/r2';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';
import { Provider } from '#/providers/provider';
import { SigV4 } from '#/providers/sigv4';
import { ObjectStorage } from '#/storage';

// --- [TYPES] ---------------------------------------------------------------------------

interface BucketObject {
    readonly key: string;
    readonly size: number;
    readonly etag: string;
    readonly httpEtag: string;
    readonly checksums: { readonly sha256?: ArrayBuffer };
    readonly uploaded: Date;
    readonly httpMetadata?: { readonly contentType?: string; readonly contentEncoding?: string };
    readonly customMetadata?: Record<string, string>;
}
interface BucketObjectBody extends BucketObject {
    readonly body: ReadableStream<Uint8Array>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_KEYS = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fail = ObjectStorageError.classify({ '10007': 'NotFound', '10020': 'InvalidKey', '10024': 'NotFound', '10031': 'PreconditionFailed', '10039': 'RangeNotSatisfiable', '10058': 'Throttled' }, (cause) => ({ code: Predicate.hasProperty(cause, 'code') && Predicate.isNumber(cause.code) ? `${cause.code}` : undefined }));
const toObjectInfo = (object: BucketObject) => ({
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

const R2 = Provider.layers(
    ({
        bucket,
        name,
        signing,
    }: {
        readonly bucket: {
            head(key: string): Promise<BucketObject | null>;
            get(key: string, options?: { readonly range?: { readonly offset: number; readonly length?: number } | Headers; readonly onlyIf?: { readonly etagMatches?: string } | Headers }): Promise<BucketObjectBody | BucketObject | null>;
            put(key: string, value: ReadableStream<Uint8Array>, options?: { readonly httpMetadata?: Headers; readonly onlyIf?: Headers; readonly customMetadata?: Record<string, string> }): Promise<BucketObject | null>;
            createMultipartUpload(
                key: string,
                options?: { readonly httpMetadata?: Headers; readonly customMetadata?: Record<string, string> },
            ): Promise<{
                uploadPart(partNumber: number, value: Uint8Array): Promise<{ readonly partNumber: number; readonly etag: string }>;
                abort(): Promise<void>;
                complete(uploadedParts: { partNumber: number; etag: string }[]): Promise<BucketObject>;
            }>;
            resumeMultipartUpload(key: string, uploadId: string): { abort(): Promise<void> };
            delete(keys: string | string[]): Promise<void>;
            list(options?: {
                readonly include?: ('httpMetadata' | 'customMetadata')[];
                readonly limit?: number;
                readonly prefix?: string;
                readonly delimiter?: string;
                readonly cursor?: string;
            }): Promise<{ readonly objects: readonly BucketObject[]; readonly delimitedPrefixes: readonly string[] } & ({ readonly truncated: true; readonly cursor: string } | { readonly truncated: false })>;
        };
        readonly name: string;
        readonly signing?: Config.Success<typeof ObjectStorage.awsEnvConfig> | undefined;
    }) =>
        ObjectStorage.make({
            objects: r2Store({ bucket, reservedPrefix: '' }),
            ...UndefinedOr.map(signing, (config) => SigV4.make(name, config)),
            head: (key) => Effect.tryPromise({ try: () => bucket.head(key), catch: fail('head', key) }).pipe(Effect.map((found) => Option.map(Option.fromNullOr(found), toObjectInfo))),
            get: Effect.fnUntraced(function* (key, { range, ifMatch }) {
                const conditions = toHeaders({ range: UndefinedOr.map(range, ({ start, end }) => `bytes=${start}-${end ?? ''}`), 'if-match': ifMatch });
                const object = yield* Effect.tryPromise({ try: () => bucket.get(key, { range: conditions, onlyIf: conditions }), catch: fail('get', key) }).pipe(
                    Effect.flatMap((result) => Effect.fromOption(Option.fromNullOr(result), ObjectStorageError.of({ _tag: 'NotFound' }, 'get', key))),
                    Effect.filterOrFail(
                        (candidate): candidate is BucketObjectBody => 'body' in candidate,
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
                return yield* Option.match(Option.fromUndefinedOr(options.size), {
                    onSome: (size) =>
                        Effect.tryPromise({ try: (signal) => bucket.put(key, Stream.toReadableStreamWith(stream, context, { signal }).pipeThrough(new FixedLengthStream(ByteSize.toBigInt(size))), { httpMetadata: headers, onlyIf: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }).pipe(
                            Effect.flatMap((stored) => Effect.fromOption(Option.map(Option.fromNullOr(stored), toObjectInfo), ObjectStorageError.of({ _tag: 'PreconditionFailed' }, 'put', key))),
                        ),
                    onNone: () =>
                        options.ifMatch === undefined && options.ifNoneMatch === undefined
                            ? Effect.gen(function* () {
                                  const upload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => bucket.createMultipartUpload(key, { httpMetadata: headers, customMetadata: { ...options.metadata } }), catch: fail('put', key) }), (opened, exit) =>
                                      Effect.tryPromise({ try: () => opened.abort(), catch: fail('abort', key) }).pipe(Effect.ignore, Effect.when(Effect.succeed(Exit.isFailure(exit)))),
                                  );
                                  const parts = yield* stream.pipe(
                                      Stream.mapAccum(
                                          (): { readonly pending: readonly Uint8Array[]; readonly held: number; readonly parts: number } => ({ pending: [], held: 0, parts: 0 }),
                                          ({ pending, held, parts: emitted }, piece) => {
                                              const queued = [...pending, piece];
                                              const total = held + piece.byteLength;
                                              const count = Math.floor(total / partSize);
                                              return Option.match(
                                                  Option.liftPredicate(count, (ready) => ready > 0),
                                                  {
                                                      onNone: () => Tuple.make({ pending: queued, held: total, parts: emitted }, Array.empty<Uint8Array<ArrayBuffer>>()),
                                                      onSome: (ready) => {
                                                          const joined = Bytes.concat(queued);
                                                          return Tuple.make(
                                                              { pending: [joined.subarray(ready * partSize)], held: total - ready * partSize, parts: emitted + ready },
                                                              Array.makeBy(ready, (index) => joined.subarray(index * partSize, (index + 1) * partSize)),
                                                          );
                                                      },
                                                  },
                                              );
                                          },
                                          { onHalt: ({ pending, held, parts: emitted }) => (held > 0 || emitted === 0 ? [Bytes.concat(pending)] : []) },
                                      ),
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
                    Effect.tryPromise({
                        try: () => bucket.list({ include: ['httpMetadata', 'customMetadata'], limit: Math.min(limit, MAX_KEYS), ...Record.filter({ prefix, delimiter, cursor }, Predicate.isString) }),
                        catch: fail('list', prefix),
                    }).pipe(Effect.map((page) => [[...page.objects.map(toObjectInfo), ...page.delimitedPrefixes], page.truncated ? Option.some(page.cursor) : Option.none()] as const)),
                ),
            abortUpload: (key, uploadId) => Effect.tryPromise({ try: () => bucket.resumeMultipartUpload(key, uploadId).abort(), catch: fail('abort', key) }).pipe(Effect.catchReason('ObjectStorageError', 'NotFound', () => Effect.void)),
        }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
