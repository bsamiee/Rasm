import { Array, ByteSize, Effect, Exit, Number, Option, Predicate, Schedule, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { StorageError } from '#/errors';
import { ObjectStorage } from '#/storage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const uploadObject = <E = never, R = never>({ key, file, sign, concurrency }: { readonly key: string; readonly file: Blob; readonly sign: (request: typeof ObjectStorage.UploadRequest.Type) => Effect.Effect<typeof ObjectStorage.Signed.Type, E, R>; readonly concurrency?: number | 'unbounded' | undefined }) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const { UploadPart, PutObject, CompleteMultipartUpload, CreateMultipartUpload, AbortMultipartUpload } = ObjectStorage.UploadRequest.cases;
            const client = (yield* HttpClient.HttpClient).pipe(HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: Schedule.exponential('250 millis').pipe(Schedule.jittered), times: 3 }), HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
            const send = (request: typeof ObjectStorage.UploadRequest.Type, body: HttpBody.HttpBody = HttpBody.empty) => sign(request).pipe(Effect.flatMap(({ url, headers }) => client.execute(HttpClientRequest.make(request.method)(url).pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers)))));
            const unavailable = StorageError.of({ _tag: 'Unavailable' }, 'put', key);
            const partSize = Math.max(ByteSize.toNumberUnsafe(ObjectStorage.multipart.partSize), Math.ceil(file.size / ObjectStorage.multipart.parts));
            if (file.size <= partSize) {
                return Stream.fromEffect(send(PutObject.make({ key }), HttpBody.raw(file))).pipe(Stream.as(file.size));
            }
            const uploadId = yield* Effect.acquireRelease(
                send(CreateMultipartUpload.make({ key })).pipe(
                    HttpClientResponse.stream,
                    Stream.pipeThroughChannel(Xml.decode()),
                    Stream.pipeThroughChannel(Xml.elements(['InitiateMultipartUploadResult', 'UploadId'])),
                    Stream.runHead,
                    Effect.map(Option.flatMap(({ children }) => Option.liftPredicate(children.filter(Predicate.isString).join('').trim(), String.isNonEmpty))),
                    Effect.flatMap(Effect.fromOption(unavailable)),
                ),
                (opened, exit) => send(AbortMultipartUpload.make({ key, uploadId: opened })).pipe(Effect.ignore, Effect.when(Effect.succeed(Exit.isFailure(exit)))),
            );
            const count = Math.ceil(file.size / partSize);
            const complete = (parts: readonly { readonly partNumber: number; readonly etag: string }[]) =>
                Stream.fromIterable(
                    Xml.toEvents({
                        name: 'CompleteMultipartUpload',
                        attributes: {},
                        children: Array.sortWith(parts, ({ partNumber }) => partNumber, Number.Order).map(({ partNumber, etag }) => ({
                            name: 'Part',
                            attributes: {},
                            children: [
                                { name: 'PartNumber', attributes: {}, children: [`${partNumber}`] },
                                { name: 'ETag', attributes: {}, children: [etag] },
                            ],
                        })),
                    }),
                ).pipe(
                    Stream.pipeThroughChannel(Xml.encodeString()),
                    Stream.mkString,
                    Effect.flatMap((body) => send(CompleteMultipartUpload.make({ key, uploadId }), HttpBody.text(body, 'application/xml'))),
                );
            return Stream.range(1, count).pipe(
                Stream.mapEffect(
                    (partNumber) => {
                        const part = file.slice((partNumber - 1) * partSize, partNumber * partSize);
                        return send(UploadPart.make({ key, uploadId, partNumber }), HttpBody.raw(part)).pipe(
                            Effect.flatMap((response) => Effect.fromOption(Headers.get(response.headers, 'etag'), unavailable)),
                            Effect.map((etag) => ({ partNumber, etag, size: part.size })),
                        );
                    },
                    { concurrency, unordered: true },
                ),
                Stream.mapAccum(
                    () => ({ parts: Array.empty<Parameters<typeof complete>[0][number]>(), uploaded: 0 }),
                    ({ parts, uploaded }, { size, ...part }) => {
                        const next = { parts: [...parts, part], uploaded: uploaded + size };
                        return [next, [next]];
                    },
                ),
                Stream.mapEffect(({ parts, uploaded }) => complete(parts).pipe(Effect.when(Effect.succeed(parts.length === count)), Effect.as(uploaded))),
            );
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { uploadObject };
