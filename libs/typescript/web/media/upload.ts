import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Duration, Effect, Option, Predicate, Queue, Ref, Schedule, Schema, Stream, String, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpClient, type HttpClientError, HttpClientRequest } from 'effect/http';
import { HtmlFiles } from 'effect/ui/html';
import { MediaError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Event = typeof Event.Type;

interface Options<E = never, R = never> {
    readonly key: string;
    readonly file: Blob;
    readonly contentType?: string | undefined;
    readonly sign: (request: typeof ObjectStorage.UploadRequest.Type) => Effect.Effect<typeof ObjectStorage.Signed.Type, E, R>;
    readonly partSize?: number | undefined;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError> | undefined;
    readonly resume?: { readonly uploadId: string; readonly parts: readonly { readonly partNumber: number; readonly etag: string; readonly bytes: number }[] } | undefined;
    readonly abortOnError?: boolean | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const multipartThreshold = 5 * 1024 * 1024;

// --- [MODELS] --------------------------------------------------------------------------

const Event = Schema.TaggedUnion({
    Started: { key: Schema.String, total: Schema.Finite, uploadId: Schema.optionalKey(Schema.String) },
    PartUploaded: { key: Schema.String, uploadId: Schema.String, partNumber: Schema.Int, etag: Schema.String, uploaded: Schema.Finite, total: Schema.Finite },
    Progress: { key: Schema.String, uploaded: Schema.Finite, total: Schema.Finite },
    Completed: { key: Schema.String, total: Schema.Finite, uploadId: Schema.optionalKey(Schema.String) },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = <E = never, R = never>({ key, file, sign, contentType, partSize = multipartThreshold, concurrency = 3, retry, resume, abortOnError = resume === undefined }: Options<E, R>) =>
    Stream.callback<Event, MediaError | HtmlFiles.FileReadError | HttpClientError.HttpClientError | E, HttpClient.HttpClient | R>((queue) =>
        Effect.gen(function* () {
            const client = (yield* HttpClient.HttpClient).pipe(HttpClient.filterStatusOk, HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
            const retrying = HttpClient.retry(client, retry ?? Schedule.exponential(Duration.millis(250)).pipe(Schedule.jittered, Schedule.upTo({ times: 3 })));
            yield* file.size === 0 || (file.size <= multipartThreshold && resume === undefined)
                ? Effect.gen(function* () {
                      yield* Queue.offer(queue, { _tag: 'Started', key, total: file.size });
                      const [{ url, headers }, bytes] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.PutObject.make({ key })), HtmlFiles.readAsBytes(file)], { concurrency: 'unbounded' });
                      yield* retrying.execute(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(bytes, contentType ?? (String.isNonEmpty(file.type) ? file.type : 'application/octet-stream'))));
                      yield* Queue.offer(queue, { _tag: 'Progress', key, uploaded: file.size, total: file.size });
                      yield* Queue.offer(queue, { _tag: 'Completed', key, total: file.size });
                  })
                : Effect.gen(function* () {
                      const uploadId = yield* Option.match(Option.fromUndefinedOr(resume?.uploadId), {
                          onSome: Effect.succeed,
                          onNone: () =>
                              sign(ObjectStorage.UploadRequest.cases.CreateMultipartUpload.make({ key })).pipe(
                                  Effect.flatMap(({ url, headers }) => retrying.execute(HttpClientRequest.post(url, { headers }))),
                                  Effect.flatMap((response) => response.text),
                                  Effect.flatMap((xml) =>
                                      Stream.make(xml).pipe(
                                          Stream.pipeThroughChannel(Xml.decodeString()),
                                          Stream.pipeThroughChannel(Xml.elements(['InitiateMultipartUploadResult', 'UploadId'])),
                                          Stream.runHead,
                                          Effect.mapBoth({ onFailure: MediaError.of({ _tag: 'Unavailable' }, key), onSuccess: Option.flatMap(({ children }) => Option.liftPredicate(children.filter(Predicate.isString).join('').trim(), String.isNonEmpty)) }),
                                          Effect.flatMap(Effect.fromOption(MediaError.of({ _tag: 'Unavailable' }, key))),
                                      ),
                                  ),
                              ),
                      });
                      yield* Queue.offer(queue, { _tag: 'Started', key, total: file.size, uploadId });
                      const size = Math.max(partSize, multipartThreshold, Math.ceil(file.size / 10_000));
                      const uploadedRef = yield* Ref.make((resume?.parts ?? []).reduce((sum, part) => sum + part.bytes, 0));
                      const resumed = new Map((resume?.parts ?? []).map(({ partNumber, etag }) => [partNumber, Effect.succeed({ partNumber, etag })] as const));
                      yield* Effect.forEach(
                          Array.range(1, Math.ceil(file.size / size)),
                          (partNumber) =>
                              resumed.get(partNumber) ??
                              Effect.gen(function* () {
                                  const [{ url, headers }, chunk] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.UploadPart.make({ key, uploadId, partNumber })), HtmlFiles.readAsBytes(file.slice((partNumber - 1) * size, Math.min(partNumber * size, file.size)))], { concurrency: 'unbounded' });
                                  const response = yield* retrying.execute(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(chunk, 'application/octet-stream')));
                                  const etag = yield* Headers.get(response.headers, 'etag').pipe(Effect.fromOption(MediaError.of({ _tag: 'Unavailable' }, key)));
                                  const uploaded = yield* Ref.updateAndGet(uploadedRef, (current) => current + chunk.byteLength);
                                  yield* Queue.offer(queue, { _tag: 'PartUploaded', key, uploadId, partNumber, etag, uploaded, total: file.size });
                                  yield* Queue.offer(queue, { _tag: 'Progress', key, uploaded, total: file.size });
                                  return { partNumber, etag };
                              }),
                          { concurrency },
                      ).pipe(
                          Effect.flatMap((uploaded) =>
                              Effect.all(
                                  [
                                      sign(ObjectStorage.UploadRequest.cases.CompleteMultipartUpload.make({ key, uploadId })),
                                      Stream.fromIterable(
                                          Xml.toEvents({
                                              name: 'CompleteMultipartUpload',
                                              attributes: {},
                                              children: uploaded.map(({ partNumber, etag }) => ({
                                                  name: 'Part',
                                                  attributes: {},
                                                  children: [
                                                      { name: 'PartNumber', attributes: {}, children: [`${partNumber}`] },
                                                      { name: 'ETag', attributes: {}, children: [etag] },
                                                  ],
                                              })),
                                          }),
                                      ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(MediaError.of({ _tag: 'Unavailable' }, 'CompleteMultipartUpload'))),
                                  ],
                                  { concurrency: 'unbounded' },
                              ),
                          ),
                          Effect.flatMap(([{ url, headers }, body]) => retrying.execute(HttpClientRequest.post(url, { headers }).pipe(HttpClientRequest.bodyText(body, 'application/xml')))),
                          Effect.andThen(Queue.offer(queue, { _tag: 'Completed', key, total: file.size, uploadId })),
                          Effect.onError(() =>
                              sign(ObjectStorage.UploadRequest.cases.AbortMultipartUpload.make({ key, uploadId })).pipe(
                                  Effect.flatMap(({ url, headers }) => client.execute(HttpClientRequest.delete(url, { headers }))),
                                  Effect.ignore,
                                  Effect.when(Effect.succeed(abortOnError)),
                              ),
                          ),
                      );
                  });
        }).pipe(Queue.into(queue)),
    );

const send = <E = never, R = never>(options: Options<E, R> & { readonly onEvent?: ((event: Event) => void) | undefined }) => stream(options).pipe(Stream.runForEach((event) => Effect.sync(() => options.onEvent?.(event))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaUpload = { stream, send, Event, multipartThreshold } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaUpload };
