import { Array, Effect, Exit, Function, Option, Predicate, Record, Stream, Struct, UndefinedOr } from 'effect';
import { ObjectStorageError } from '#/errors';
import type { SignatureV4 } from '#/signature-v4';
import { ObjectStorage } from '#/storage';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_KEYS = 1000;

// --- [OPERATIONS] ----------------------------------------------------------------------

const classify = ObjectStorageError.classify({ '10007': 'NotFound', '10020': 'InvalidKey', '10024': 'NotFound', '10031': 'PreconditionFailed', '10039': 'RangeNotSatisfiable', '10058': 'Throttled' }, (cause) => ({
    code: Predicate.isError(cause) ? /\((?<code>\d+)\)$/v.exec(cause.message)?.groups?.['code'] : undefined,
}));

const describe = ({ key, size, httpMetadata, httpEtag, uploaded, checksums, customMetadata }: R2Object) => ({ ...httpMetadata, key, size, etag: httpEtag, digest: UndefinedOr.map(checksums.sha256, (sha256) => new Uint8Array(sha256).toBase64()), lastModified: uploaded, metadata: customMetadata });

const requireObject =
    (reason: 'NotFound' | 'PreconditionFailed') =>
    <A>(value: A | null) =>
        Effect.fromOption(Option.fromNullOr(value), () => ({ _tag: reason }));

const onlyIf = (conditions: Record.ReadonlyRecord<string, string | undefined>) => new Headers(Record.filter(conditions, Predicate.isNotUndefined));

// --- [COMPOSITION] ---------------------------------------------------------------------

const R2 = ObjectStorage.driver(({ bucket, signature }: { readonly bucket: R2Bucket; readonly signature?: SignatureV4 | undefined }) =>
    Effect.succeed({
        isKey: Function.constTrue,
        head: (key) => classify.request(() => bucket.head(key)).pipe(Effect.flatMap(requireObject('NotFound')), Effect.map(describe)),

        get: (key, { range, ifMatch }) =>
            classify
                .request(() => bucket.get(key, { onlyIf: onlyIf({ 'if-match': ifMatch }), ...(range !== undefined && { range: { offset: range.start, ...(range.end !== undefined && { length: range.end - range.start + 1 }) } }) }))
                .pipe(
                    Effect.flatMap(requireObject('NotFound')),
                    Effect.filterOrFail(
                        (object) => 'body' in object,
                        () => ({ _tag: 'PreconditionFailed' as const }),
                    ),
                    Effect.map((object) => ({ info: describe(object), range: UndefinedOr.map(range, ({ start, end = object.size - 1 }) => ({ start, end: Math.min(end, object.size - 1) })), stream: Stream.fromReadableStream<Uint8Array, ReturnType<typeof classify>>({ evaluate: () => object.body, onError: classify }) })),
                ),

        list: {
            limit: MAX_KEYS,
            entries: (scope, pageSize) =>
                Stream.paginate(undefined, (cursor: string | undefined) =>
                    Effect.map(
                        classify.request(() => bucket.list({ ...scope, include: ['httpMetadata', 'customMetadata'], limit: pageSize, ...(cursor !== undefined && { cursor }) })),
                        (page) => [[...page.objects.map(describe), ...page.delimitedPrefixes], page.truncated ? Option.some(page.cursor) : Option.none()] as const,
                    ),
                ),
        },

        put: Effect.fnUntraced(function* (key, stream, { attributes: { metadata, ...httpMetadata }, size, partSize, concurrency, condition }) {
            const objectMetadata = { httpMetadata, customMetadata: { ...metadata } };
            const context = yield* Effect.context<never>();
            return yield* UndefinedOr.match(size, {
                onDefined: (length) =>
                    classify
                        .request(({ abortSignal }) => bucket.put(key, Stream.toReadableStreamWith(stream, context, { signal: abortSignal }).pipeThrough(new FixedLengthStream(length)), { ...objectMetadata, onlyIf: onlyIf({ 'if-match': condition.ifMatch, 'if-none-match': condition.ifNoneMatch }) }))
                        .pipe(Effect.flatMap(requireObject('PreconditionFailed')), Effect.map(describe)),
                onUndefined: () =>
                    Array.isReadonlyArrayEmpty(Struct.keys(condition))
                        ? Effect.gen(function* () {
                              const upload = yield* Effect.acquireRelease(
                                  classify.request(() => bucket.createMultipartUpload(key, objectMetadata)),
                                  (opened, exit) => (Exit.isFailure(exit) ? Effect.ignore(classify.request(() => opened.abort())) : Effect.void),
                              );

                              const reader = yield* Effect.acquireRelease(
                                  Effect.sync(() => Stream.toReadableStreamWith(stream, context).pipeThrough(new IdentityTransformStream()).getReader({ mode: 'byob' })),
                                  (acquired) => Effect.ignore(classify.request(() => acquired.cancel())),
                              );

                              const parts = yield* Stream.paginate(1, (partNumber) =>
                                  Effect.map(
                                      classify.request(() => reader.readAtLeast(partSize, new Uint8Array(partSize))),
                                      ({ value = new Uint8Array() }) => [partNumber > 1 && value.byteLength === 0 ? [] : [{ partNumber, value }], value.byteLength === partSize ? Option.some(partNumber + 1) : Option.none()] as const,
                                  ),
                              ).pipe(
                                  Stream.mapEffect(({ partNumber, value }) => classify.request(() => upload.uploadPart(partNumber, value)), { concurrency }),
                                  Stream.runCollect,
                              );

                              return describe(yield* classify.request(() => upload.complete([...parts])));
                          }).pipe(Effect.scoped)
                        : Effect.fail({ _tag: 'Unsupported' as const }),
            });
        }),

        delete: { limit: MAX_KEYS, run: (keys) => classify.request(() => bucket.delete([...keys])) },
        abortUpload: (key, uploadId) => classify.request(() => bucket.resumeMultipartUpload(key, uploadId).abort()),
        endpoint: signature?.bucketUrl,
        sign: signature?.sign,
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { R2 };
