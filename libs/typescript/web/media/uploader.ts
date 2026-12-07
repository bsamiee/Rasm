import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Duration, Effect, Option, Predicate, Schedule, Stream, String, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { MediaError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface UploadProgress {
    readonly uploaded: number;
    readonly total: number;
}

interface UploadOptions<E = never, R = never> {
    readonly key: string;
    readonly file: Blob;
    readonly contentType?: string | undefined;
    readonly sign: (request: typeof ObjectStorage.UploadRequest.Type) => Effect.Effect<typeof ObjectStorage.Signed.Type, E, R>;
    readonly partSize?: number | undefined;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError> | undefined;
    readonly onProgress?: ((progress: UploadProgress) => void) | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MULTIPART_THRESHOLD = 5 * 1024 * 1024;
const MAX_PARTS = 10_000;
const DEFAULT_CONCURRENCY = 3;
const defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError> = Schedule.exponential(Duration.millis(250)).pipe(Schedule.jittered, Schedule.upTo({ times: 3 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const executeOk = (request: HttpClientRequest.HttpClientRequest, retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError>) =>
    HttpClient.HttpClient.use((client) => client.execute(request).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.retry(retry), Effect.provideService(HttpClient.TracerPropagationEnabled, false)));

const readUploadId = (xml: string, key: string): Effect.Effect<string, MediaError> =>
    Stream.make(xml).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.pipeThroughChannel(Xml.elements(['InitiateMultipartUploadResult', 'UploadId'])),
        Stream.runHead,
        Effect.mapError(MediaError.of('Unavailable', key)),
        Effect.flatMap(
            Option.match({
                onNone: () => MediaError.of('Unavailable', key)(),
                onSome: ({ children }) => {
                    const value = children.filter(Predicate.isString).join('').trim();
                    return String.isNonEmpty(value) ? Effect.succeed(value) : MediaError.of('Unavailable', key)();
                },
            }),
        ),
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
    ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(MediaError.of('Unavailable', 'CompleteMultipartUpload')));

const upload = Effect.fn('Uploader.upload')(function* <E = never, R = never>(options: UploadOptions<E, R>) {
    const { key, file, sign, onProgress, concurrency = DEFAULT_CONCURRENCY, retry = defaultRetry } = options;
    const contentType = options.contentType ?? (String.isNonEmpty(file.type) ? file.type : 'application/octet-stream');
    if (file.size <= MULTIPART_THRESHOLD) {
        const [{ url, headers }, bytes] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.PutObject.make({ key })), Effect.tryPromise({ try: () => file.bytes(), catch: MediaError.of('Unreadable', key) })], { concurrency: 'unbounded' });
        yield* executeOk(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(bytes, contentType)), retry);
        onProgress?.({ uploaded: file.size, total: file.size });
        return;
    }
    const created = yield* sign(ObjectStorage.UploadRequest.cases.CreateMultipartUpload.make({ key }));
    const initXml = yield* executeOk(HttpClientRequest.post(created.url, { headers: created.headers }), retry).pipe(Effect.flatMap((response) => response.text));
    const uploadId = yield* readUploadId(initXml, key);
    const abort = sign(ObjectStorage.UploadRequest.cases.AbortMultipartUpload.make({ key, uploadId })).pipe(
        Effect.flatMap(({ url, headers }) => executeOk(HttpClientRequest.delete(url, { headers }), Schedule.recurs(0))),
        Effect.ignore,
    );
    const partSize = Math.max(options.partSize ?? MULTIPART_THRESHOLD, MULTIPART_THRESHOLD, Math.ceil(file.size / MAX_PARTS));
    const partCount = Math.ceil(file.size / partSize);
    const progress = { uploaded: 0 };
    const uploadPartsAndComplete = Effect.gen(function* () {
        const uploaded = yield* Effect.forEach(
            Array.range(1, partCount),
            Effect.fnUntraced(function* (partNumber) {
                const start = (partNumber - 1) * partSize;
                const end = Math.min(start + partSize, file.size);
                const [{ url, headers }, chunk] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.UploadPart.make({ key, uploadId, partNumber })), Effect.tryPromise({ try: () => file.slice(start, end).bytes(), catch: MediaError.of('Unreadable', key) })], { concurrency: 'unbounded' });
                const response = yield* executeOk(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(chunk, 'application/octet-stream')), retry);
                const etag = yield* Headers.get(response.headers, 'etag').pipe(Effect.fromOption(MediaError.of('Unavailable', key)));
                progress.uploaded += chunk.byteLength;
                onProgress?.({ uploaded: progress.uploaded, total: file.size });
                return { partNumber, etag };
            }),
            { concurrency },
        );
        const [completed, body] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.CompleteMultipartUpload.make({ key, uploadId })), encodeCompleteXml(uploaded)], { concurrency: 'unbounded' });
        yield* executeOk(HttpClientRequest.post(completed.url, { headers: completed.headers }).pipe(HttpClientRequest.bodyText(body, 'application/xml')), retry);
    });
    yield* uploadPartsAndComplete.pipe(
        Effect.onInterrupt(() => abort),
        Effect.onError(() => abort),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = { upload, multipartThreshold: MULTIPART_THRESHOLD } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader, type UploadOptions, type UploadProgress };
