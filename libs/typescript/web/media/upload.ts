import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, type Cause, Data, Duration, Effect, Exit, Option, Predicate, Queue, Ref, Schedule, Stream, String, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { HtmlFiles } from 'effect/ui/html';
import { MediaError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Event = Data.TaggedEnum<{
    readonly Started: { readonly key: string; readonly total: number; readonly uploadId?: string | undefined };
    readonly PartUploaded: { readonly key: string; readonly uploadId: string; readonly partNumber: number; readonly etag: string; readonly uploaded: number; readonly total: number };
    readonly Progress: { readonly key: string; readonly uploaded: number; readonly total: number };
    readonly Completed: { readonly key: string; readonly total: number; readonly uploadId?: string | undefined };
}>;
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

const PART_LIMITS = { minBytes: 5 * 1024 * 1024, maxParts: 10_000, concurrency: 3 } as const;
const defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError> = Schedule.exponential(Duration.millis(250)).pipe(Schedule.jittered, Schedule.upTo({ times: 3 }));

// --- [MODELS] --------------------------------------------------------------------------

const Events = Data.taggedEnum<Event>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const executeOk = (request: HttpClientRequest.HttpClientRequest, retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError>) =>
    HttpClient.HttpClient.use((client) => client.execute(request).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.retry(retry), Effect.provideService(HttpClient.TracerPropagationEnabled, false)));

const readBytes = (blob: Blob, key: string): Effect.Effect<Uint8Array<ArrayBuffer>, MediaError> =>
    HtmlFiles.readAsBytes(blob).pipe(Effect.mapBoth({ onSuccess: (bytes) => (bytes.buffer instanceof ArrayBuffer ? new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength) : new Uint8Array(bytes)), onFailure: MediaError.of({ _tag: 'Unreadable' }, key) }));

const readUploadId = (xml: string, key: string): Effect.Effect<string, MediaError> =>
    Stream.make(xml).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.pipeThroughChannel(Xml.elements(['InitiateMultipartUploadResult', 'UploadId'])),
        Stream.runHead,
        Effect.mapBoth({ onFailure: MediaError.of({ _tag: 'Unavailable' }, key), onSuccess: Option.flatMap(({ children }) => Option.liftPredicate(children.filter(Predicate.isString).join('').trim(), String.isNonEmpty)) }),
        Effect.flatMap(Effect.fromOption(MediaError.of({ _tag: 'Unavailable' }, key))),
    );

const encodeCompleteXml = (parts: readonly { readonly partNumber: number; readonly etag: string }[]): Effect.Effect<string, MediaError> =>
    Stream.fromIterable(
        Xml.toEvents({
            name: 'CompleteMultipartUpload',
            attributes: {},
            children: parts.map(({ partNumber, etag }) => ({
                name: 'Part',
                attributes: {},
                children: [
                    { name: 'PartNumber', attributes: {}, children: [`${partNumber}`] },
                    { name: 'ETag', attributes: {}, children: [etag] },
                ],
            })),
        }),
    ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(MediaError.of({ _tag: 'Unavailable' }, 'CompleteMultipartUpload')));

const runSingle = Effect.fnUntraced(function* <E, R>({ key, file, sign }: Options<E, R>, contentType: string, retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError>, emit: (event: Event) => Effect.Effect<boolean>) {
    yield* emit(Events.Started({ key, total: file.size }));
    const [{ url, headers }, bytes] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.PutObject.make({ key })), readBytes(file, key)], { concurrency: 'unbounded' });
    yield* executeOk(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(bytes, contentType)), retry);
    yield* emit(Events.Progress({ key, uploaded: file.size, total: file.size }));
    yield* emit(Events.Completed({ key, total: file.size }));
});

const runMultipart = Effect.fnUntraced(function* <E, R>(options: Options<E, R>, retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError>, emit: (event: Event) => Effect.Effect<boolean>) {
    const { key, file, sign, concurrency = PART_LIMITS.concurrency, resume, abortOnError = resume === undefined } = options;
    const uploadId = yield* Option.match(Option.fromUndefinedOr(resume?.uploadId), {
        onSome: Effect.succeed,
        onNone: () =>
            sign(ObjectStorage.UploadRequest.cases.CreateMultipartUpload.make({ key })).pipe(
                Effect.flatMap(({ url, headers }) => executeOk(HttpClientRequest.post(url, { headers }), retry)),
                Effect.flatMap((res) => res.text),
                Effect.flatMap((xml) => readUploadId(xml, key)),
            ),
    });
    yield* emit(Events.Started({ key, total: file.size, uploadId }));
    const partSize = Math.max(options.partSize ?? PART_LIMITS.minBytes, PART_LIMITS.minBytes, Math.ceil(file.size / PART_LIMITS.maxParts));
    const existing = new Map((resume?.parts ?? []).map((part) => [part.partNumber, part] as const));
    const uploadedRef = yield* Ref.make((resume?.parts ?? []).reduce((sum, part) => sum + part.bytes, 0));
    const uploadPart = Effect.fnUntraced(function* (partNumber: number) {
        const start = (partNumber - 1) * partSize;
        const [{ url, headers }, chunk] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.UploadPart.make({ key, uploadId, partNumber })), readBytes(file.slice(start, Math.min(start + partSize, file.size)), key)], { concurrency: 'unbounded' });
        const response = yield* executeOk(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(chunk, 'application/octet-stream')), retry);
        const etag = yield* Headers.get(response.headers, 'etag').pipe(Effect.fromOption(MediaError.of({ _tag: 'Unavailable' }, key)));
        const uploaded = yield* Ref.updateAndGet(uploadedRef, (current) => current + chunk.byteLength);
        yield* emit(Events.PartUploaded({ key, uploadId, partNumber, etag, uploaded, total: file.size }));
        yield* emit(Events.Progress({ key, uploaded, total: file.size }));
        return { partNumber, etag };
    });
    const complete = Effect.gen(function* () {
        const uploaded = yield* Effect.forEach(Array.range(1, Math.ceil(file.size / partSize)), (partNumber) => Option.match(Option.fromUndefinedOr(existing.get(partNumber)), { onSome: ({ etag }) => Effect.succeed({ partNumber, etag }), onNone: () => uploadPart(partNumber) }), { concurrency });
        const [completed, body] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.CompleteMultipartUpload.make({ key, uploadId })), encodeCompleteXml(uploaded)], { concurrency: 'unbounded' });
        yield* executeOk(HttpClientRequest.post(completed.url, { headers: completed.headers }).pipe(HttpClientRequest.bodyText(body, 'application/xml')), retry);
        yield* emit(Events.Completed({ key, total: file.size, uploadId }));
    });
    const abort = sign(ObjectStorage.UploadRequest.cases.AbortMultipartUpload.make({ key, uploadId })).pipe(
        Effect.flatMap(({ url, headers }) => executeOk(HttpClientRequest.delete(url, { headers }), Schedule.recurs(0))),
        Effect.ignore,
    );
    yield* Effect.onExit(complete, (exit) => (abortOnError && Exit.isFailure(exit) ? abort : Effect.void));
});

const stream = <E = never, R = never>(options: Options<E, R>): Stream.Stream<Event, MediaError | HttpClientError.HttpClientError | E, HttpClient.HttpClient | R> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const events = yield* Effect.acquireRelease(Queue.make<Event, MediaError | HttpClientError.HttpClientError | E | Cause.Done>(), Queue.shutdown);
            const contentType = options.contentType ?? (String.isNonEmpty(options.file.type) ? options.file.type : 'application/octet-stream');
            const retry = options.retry ?? defaultRetry;
            const emit = (event: Event) => Queue.offer(events, event);
            const task = options.file.size === 0 || (options.file.size <= PART_LIMITS.minBytes && options.resume === undefined) ? runSingle(options, contentType, retry, emit) : runMultipart(options, retry, emit);
            yield* task.pipe(Queue.into(events), Effect.forkScoped);
            return Stream.fromQueue(events);
        }),
    );

const send = <E = never, R = never>(options: Options<E, R> & { readonly onEvent?: ((event: Event) => void) | undefined }): Effect.Effect<void, MediaError | HttpClientError.HttpClientError | E, HttpClient.HttpClient | R> => stream(options).pipe(Stream.runForEach((event) => Effect.sync(() => options.onEvent?.(event))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaUpload = { stream, send, Event: Events, multipartThreshold: PART_LIMITS.minBytes } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaUpload };
