import { Array, ByteSize, Chunk, Effect, Exit, Number, Option, Record, Schedule, Schema, Stream, String, Struct, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ObjectStorageError } from '#/errors';
import { PresignedUrl } from '#/presigned-url';

// --- [TYPES] ---------------------------------------------------------------------------

const PartNumber = Schema.FiniteFromString.pipe(Schema.decodeTo(PresignedUrl.Upload.cases.UploadPart.fields.partNumber));
const Part = Schema.Struct({ PartNumber, ETag: Schema.String });
const ListPartsResult = Schema.Struct({ IsTruncated: Schema.Literals(['true', 'false']).transform([true, false]), NextPartNumberMarker: Schema.optionalKey(PartNumber), Part: Part.pipe(Schema.fieldsAssign({ Size: Schema.FiniteFromString }), Schema.Array) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeListPartsResult = Schema.decodeUnknownEffect(ListPartsResult);
const encodeParts = Schema.toEncoderXml(Schema.Array(Part), { rootName: 'CompleteMultipartUpload', arrayItemName: 'Part', pretty: false });

const raiseErrorDocument = (response: HttpClientResponse.HttpClientResponse) => Effect.map(response.text, (body) => (/<\/Error>\s*$/v.test(body) ? HttpClientResponse.fromWeb(response.request, new Response(body, { status: 503 })) : response));

const fields = (element: Xml.Element) => Record.fromIterableWith(Xml.children(element, '*'), (child) => [child.name, Xml.text(child)]);

const uploadObject = Effect.fnUntraced(function* <E = never, R = never>({
    key,
    file,
    sign,
    concurrency,
    partSize,
    retry = Schedule.exponential('250 millis').pipe(Schedule.jittered, Schedule.upTo({ times: 3 })),
    uploadId,
    abortOnError = uploadId === undefined,
}: {
    readonly key: string;
    readonly file: Blob;
    readonly sign: (request: typeof PresignedUrl.Upload.Type) => Effect.Effect<PresignedUrl, E, R>;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly partSize?: ByteSize.ByteSize | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError | HttpClientResponse.HttpClientResponse> | undefined;
    readonly uploadId?: string | undefined;
    readonly abortOnError?: boolean | undefined;
}) {
    const { AbortMultipartUpload, CompleteMultipartUpload, CreateMultipartUpload, ListParts, PutObject, UploadPart } = PresignedUrl.Upload.cases;
    const client = (yield* HttpClient.HttpClient).pipe(HttpClient.filterStatusOk, HttpClient.transformResponse(Effect.flatMap(raiseErrorDocument)), HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: retry }), HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
    const send = (request: typeof PresignedUrl.Upload.Type, body: HttpBody.HttpBody = HttpBody.empty) => Effect.flatMap(sign(request), ({ method, url, headers }) => client.execute(HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers))));
    const progress = (uploaded: number, id?: string) => ({ uploaded: ByteSize.bytes(uploaded), uploadId: Option.fromUndefinedOr(id) });
    const chunkSize = PresignedUrl.partSize(file.size, partSize);
    const multipart = Effect.gen(function* () {
        const unavailable = ObjectStorageError.from({ _tag: 'Unavailable' }, 'put', { key });
        const decodeResponse =
            <A>(root: string, decode: (element: Xml.Element) => Effect.Effect<A, unknown>) =>
            ({ text }: HttpClientResponse.HttpClientResponse) =>
                text.pipe(
                    Effect.map(Xml.parse),
                    Effect.flatMap(Effect.fromResult),
                    Effect.filterOrFail(({ name }) => name === root),
                    Effect.flatMap(decode),
                    Effect.mapError(unavailable),
                );

        // --- [LISTED_PARTS]

        const partCount = Math.ceil(file.size / chunkSize);
        const slice = (partNumber: number) => file.slice((partNumber - 1) * chunkSize, partNumber * chunkSize);
        const create = Effect.flatMap(
            send(CreateMultipartUpload.make({ key })),
            decodeResponse('InitiateMultipartUploadResult', (element) => Xml.child(element, 'UploadId').pipe(Option.map(Xml.text), Option.filter(String.isNonEmpty), Effect.fromOption)),
        );
        const activeUploadId = yield* Effect.acquireRelease(uploadId === undefined ? create : Effect.succeed(uploadId), (openUploadId, exit) => (abortOnError && Exit.isFailure(exit) ? Effect.ignore(send(AbortMultipartUpload.make({ key, uploadId: openUploadId }))) : Effect.void));
        const upload = { key, uploadId: activeUploadId };
        const listParts = Effect.fnUntraced(function* (partNumberMarker: number | undefined) {
            const page = yield* Effect.flatMap(
                send(ListParts.make({ ...upload, partNumberMarker })),
                decodeResponse('ListPartsResult', (element) => decodeListPartsResult({ ...fields(element), Part: Xml.children(element, 'Part').map(fields) })),
            );
            return [page.Part, page.IsTruncated ? Option.fromUndefinedOr(page.NextPartNumberMarker) : Option.none()] as const;
        });
        const listedParts = yield* (uploadId === undefined ? Stream.empty : Stream.paginate(undefined, listParts)).pipe(
            Stream.filter((part) => part.PartNumber <= partCount && part.Size === slice(part.PartNumber).size),
            Stream.runCollect,
            Effect.map((parts) => new Map(parts.map((part) => [part.PartNumber, part]))),
        );

        // --- [MISSING_PARTS]

        const sendPart = Effect.fnUntraced(function* (partNumber: number) {
            const body = slice(partNumber);
            const { headers } = yield* send(UploadPart.make({ ...upload, partNumber }), HttpBody.raw(body));
            return { PartNumber: partNumber, ETag: yield* Effect.fromOption(Headers.get(headers, 'etag'), unavailable), Size: body.size };
        });
        const complete = (parts: readonly (typeof Part.Type)[]) =>
            encodeParts(Array.sortWith(parts, Struct.get('PartNumber'), Number.Order)).pipe(
                Effect.orDie,
                Effect.flatMap((body) => send(CompleteMultipartUpload.make(upload), HttpBody.text(body, 'application/xml'))),
                Effect.flatMap(decodeResponse('CompleteMultipartUploadResult', () => Effect.void)),
            );
        return Stream.range(1, partCount).pipe(
            Stream.filter((partNumber) => !listedParts.has(partNumber)),
            Stream.mapEffect(sendPart, { concurrency, unordered: true }),
            Stream.scan(
                () => ({ parts: Chunk.fromIterable(listedParts.values()), uploaded: Number.sumAll(listedParts.values().map(Struct.get('Size'))) }),
                ({ parts, uploaded }, part) => ({ parts: Chunk.append(parts, part), uploaded: uploaded + part.Size }),
            ),
            Stream.tap(({ parts }) => (Chunk.size(parts) === partCount ? complete(Chunk.toReadonlyArray(parts)) : Effect.void)),
            Stream.map(({ uploaded }) => progress(uploaded, activeUploadId)),
        );
    });
    return file.size === 0 || (uploadId === undefined && file.size <= chunkSize) ? Stream.concat(Stream.make(progress(0)), Stream.fromEffect(Effect.as(send(PutObject.make({ key }), HttpBody.raw(file)), progress(file.size)))) : yield* multipart;
}, Stream.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { uploadObject };
