import { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Duration, Effect, Option, Predicate, Schedule, Stream, String, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { MediaError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PART_LIMITS = { minBytes: 5 * 1024 * 1024, maxParts: 10_000, concurrency: 3 } as const;
const defaultRetry: Schedule.Schedule<unknown, HttpClientError.HttpClientError> = Schedule.exponential(Duration.millis(250)).pipe(Schedule.jittered, Schedule.upTo({ times: 3 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const executeOk = (request: HttpClientRequest.HttpClientRequest, retry: Schedule.Schedule<unknown, HttpClientError.HttpClientError>) =>
    HttpClient.HttpClient.use((client) => client.execute(request).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.retry(retry), Effect.provideService(HttpClient.TracerPropagationEnabled, false)));

const readBytes = (blob: Blob, key: string) => Effect.tryPromise({ try: () => blob.bytes(), catch: MediaError.of('Unreadable', key) });

const readUploadId = (xml: string, key: string): Effect.Effect<string, MediaError> =>
    Stream.make(xml).pipe(
        Stream.pipeThroughChannel(Xml.decodeString()),
        Stream.pipeThroughChannel(Xml.elements(['InitiateMultipartUploadResult', 'UploadId'])),
        Stream.runHead,
        Effect.mapBoth({
            onFailure: MediaError.of('Unavailable', key),
            onSuccess: Option.flatMap(({ children }) => Option.filter(Option.some(children.filter(Predicate.isString).join('').trim()), String.isNonEmpty)),
        }),
        Effect.flatMap(Effect.fromOption(MediaError.of('Unavailable', key))),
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

const upload = Effect.fn('Uploader.upload')(function* <E = never, R = never>(options: {
    readonly key: string;
    readonly file: Blob;
    readonly contentType?: string | undefined;
    readonly sign: (request: typeof ObjectStorage.UploadRequest.Type) => Effect.Effect<typeof ObjectStorage.Signed.Type, E, R>;
    readonly partSize?: number | undefined;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError> | undefined;
    readonly onProgress?: ((progress: { readonly uploaded: number; readonly total: number }) => void) | undefined;
}) {
    const { key, file, sign, onProgress, concurrency = PART_LIMITS.concurrency, retry = defaultRetry } = options;
    const contentType = options.contentType ?? (String.isNonEmpty(file.type) ? file.type : 'application/octet-stream');
    if (file.size <= PART_LIMITS.minBytes) {
        const [{ url, headers }, bytes] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.PutObject.make({ key })), readBytes(file, key)], { concurrency: 'unbounded' });
        yield* executeOk(HttpClientRequest.put(url, { headers }).pipe(HttpClientRequest.bodyUint8Array(bytes, contentType)), retry);
        onProgress?.({ uploaded: file.size, total: file.size });
        return;
    }
    const created = yield* sign(ObjectStorage.UploadRequest.cases.CreateMultipartUpload.make({ key }));
    const initXml = yield* executeOk(HttpClientRequest.post(created.url, { headers: created.headers }), retry).pipe(Effect.flatMap((response) => response.text));
    const uploadId = yield* readUploadId(initXml, key);
    const partSize = Math.max(options.partSize ?? PART_LIMITS.minBytes, PART_LIMITS.minBytes, Math.ceil(file.size / PART_LIMITS.maxParts));
    const progress = { uploaded: 0 };
    const complete = Effect.gen(function* () {
        const uploaded = yield* Effect.forEach(
            Array.range(1, Math.ceil(file.size / partSize)),
            Effect.fnUntraced(function* (partNumber) {
                const start = (partNumber - 1) * partSize;
                const [{ url, headers }, chunk] = yield* Effect.all([sign(ObjectStorage.UploadRequest.cases.UploadPart.make({ key, uploadId, partNumber })), readBytes(file.slice(start, Math.min(start + partSize, file.size)), key)], { concurrency: 'unbounded' });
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
    const abort = sign(ObjectStorage.UploadRequest.cases.AbortMultipartUpload.make({ key, uploadId })).pipe(
        Effect.flatMap(({ url, headers }) => executeOk(HttpClientRequest.delete(url, { headers }), Schedule.recurs(0))),
        Effect.ignore,
    );
    yield* Effect.onError(complete, () => abort);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = { upload, multipartThreshold: PART_LIMITS.minBytes } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
