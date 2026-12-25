import { Array, ByteSize, Chunk, Effect, Exit, Number, Option, Record, Schedule, Schema, Stream, String, Struct, type Types } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { ObjectStorageError } from '#/errors';
import { PresignedUrl } from '#/presigned-url';

// --- [TYPES] ---------------------------------------------------------------------------

const PartNumber = Schema.FiniteFromString.pipe(Schema.decodeTo(PresignedUrl.Upload.cases.UploadPart.fields.partNumber));
const Part = Schema.Struct({ PartNumber, ETag: Schema.String });
const ListPartsResult = Schema.Struct({ IsTruncated: Schema.Literals(['true', 'false']), NextPartNumberMarker: Schema.optionalKey(PartNumber), Part: Part.pipe(Schema.fieldsAssign({ Size: Schema.FiniteFromString }), Schema.Array) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeListPartsResult = Schema.decodeUnknownEffect(ListPartsResult);
const encodeParts = Schema.toEncoderXml(Schema.Array(Part), { rootName: 'CompleteMultipartUpload', arrayItemName: 'Part', pretty: false });

const raiseErrorDocument = (response: HttpClientResponse.HttpClientResponse) => (response.request.method === 'POST' ? Effect.map(response.text, (body) => (/<\/Error>\s*$/v.test(body) ? HttpClientResponse.fromWeb(response.request, new Response(body, { status: 503 })) : response)) : Effect.succeed(response));

const fields = (element: Xml.Element) => Record.fromIterableWith(Xml.children(element, '*'), (child) => [child.name, Xml.text(child)]);

const uploadObject = Effect.fnUntraced(function* <E = never, R = never>({
    key,
    file,
    sign,
    concurrency,
    partSize,
    retry = Schedule.exponential('250 millis').pipe(Schedule.jittered, Schedule.upTo({ times: 3 })),
    resume,
    abortOnError = resume === undefined,
}: {
    readonly key: string;
    readonly file: Blob;
    readonly sign: (request: typeof PresignedUrl.Upload.Type) => Effect.Effect<PresignedUrl, E, R>;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly partSize?: ByteSize.ByteSize | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError | HttpClientResponse.HttpClientResponse> | undefined;
    readonly resume?: string | undefined;
    readonly abortOnError?: boolean | undefined;
}) {
    const { AbortMultipartUpload, CompleteMultipartUpload, CreateMultipartUpload, ListParts, PutObject, UploadPart } = PresignedUrl.Upload.cases;
    const client = (yield* HttpClient.HttpClient).pipe(HttpClient.transformResponse(Effect.flatMap(raiseErrorDocument)), HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: retry }), HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
    const send = (request: typeof PresignedUrl.Upload.Type, body: HttpBody.HttpBody = HttpBody.empty) => Effect.flatMap(sign(request), ({ method, url, headers }) => client.execute(HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers))));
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

    // --- [HELD]

    const chunkSize = PresignedUrl.partSize(file.size, partSize);
    const inParts = file.size > 0 && (resume !== undefined || file.size > chunkSize);
    const partCount = inParts ? Math.ceil(file.size / chunkSize) : 1;
    const slice = (partNumber: number) => (inParts ? file.slice((partNumber - 1) * chunkSize, partNumber * chunkSize) : file);
    const create = Effect.flatMap(
        send(CreateMultipartUpload.make({ key })),
        decodeResponse('InitiateMultipartUploadResult', (element) => Xml.child(element, 'UploadId').pipe(Option.map(Xml.text), Option.filter(String.isNonEmpty), Effect.fromOption)),
    );
    const open = Effect.acquireRelease(resume === undefined ? create : Effect.succeed(resume), (uploadId, exit) => (abortOnError && Exit.isFailure(exit) ? Effect.ignore(send(AbortMultipartUpload.make({ key, uploadId }))) : Effect.void));
    const openUploadId = yield* inParts ? Effect.asSome(open) : Effect.succeedNone;
    const listParts = Effect.fnUntraced(function* (partNumberMarker: number | undefined) {
        const listing = ListParts.make({ key, uploadId: resume ?? '', partNumberMarker });
        const page = yield* Effect.flatMap(
            send(listing),
            decodeResponse('ListPartsResult', (element) => decodeListPartsResult({ ...fields(element), Part: Xml.children(element, 'Part').map(fields) })),
        );
        return [page.Part, page.IsTruncated === 'true' ? Option.fromUndefinedOr(page.NextPartNumberMarker) : Option.none()] as const;
    });
    const listedParts = yield* (inParts && resume !== undefined ? Stream.paginate(undefined, listParts) : Stream.empty).pipe(
        Stream.filter((part) => part.PartNumber <= partCount && part.Size === slice(part.PartNumber).size),
        Stream.runCollect,
    );

    // --- [MISSING]

    const sendPart = Effect.fnUntraced(function* (partNumber: number) {
        const body = slice(partNumber);
        const request = Option.match(openUploadId, { onNone: () => PutObject.make({ key }), onSome: (opened) => UploadPart.make({ key, uploadId: opened, partNumber }) });
        const { headers } = yield* send(request, HttpBody.raw(body));
        const etag = Option.isNone(openUploadId) ? '' : yield* Effect.fromOption(Headers.get(headers, 'etag'), unavailable);
        return { PartNumber: partNumber, ETag: etag, Size: body.size };
    });
    const complete = (parts: readonly (typeof Part.Type)[]) =>
        Option.match(openUploadId, {
            onNone: () => Effect.void,
            onSome: (opened) =>
                encodeParts(Array.sortWith(parts, Struct.get('PartNumber'), Number.Order)).pipe(
                    Effect.orDie,
                    Effect.flatMap((body) => send(CompleteMultipartUpload.make({ key, uploadId: opened }), HttpBody.text(body, 'application/xml'))),
                    Effect.flatMap(decodeResponse('CompleteMultipartUploadResult', () => Effect.void)),
                ),
        });
    const listed = new Set(listedParts.map(Struct.get('PartNumber')));
    return Stream.fromIterable(Array.range(1, partCount).filter((partNumber) => !listed.has(partNumber))).pipe(
        Stream.mapEffect(sendPart, { concurrency, unordered: true }),
        Stream.scan(
            () => ({ parts: Chunk.fromIterable(listedParts), uploaded: Number.sumAll(listedParts.map(Struct.get('Size'))) }),
            ({ parts, uploaded }, part) => ({ parts: Chunk.append(parts, part), uploaded: uploaded + part.Size }),
        ),
        Stream.tap(({ parts }) => (Chunk.size(parts) === partCount ? complete(Chunk.toReadonlyArray(parts)) : Effect.void)),
        Stream.map(({ uploaded }) => ({ uploaded: ByteSize.bytes(uploaded), uploadId: openUploadId })),
    );
}, Stream.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { uploadObject };
