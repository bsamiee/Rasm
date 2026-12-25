import { Array, ByteSize, Chunk, Effect, Exit, Number, Option, Record, Schedule, Schema, Stream, String, Struct, type Types, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import { ObjectStorageError } from '#/errors';
import { PresignedUrl } from '#/presigned-url';

// --- [TYPES] ---------------------------------------------------------------------------

const PartNumber = Schema.FiniteFromString.pipe(Schema.decodeTo(PresignedUrl.Upload.cases.UploadPart.fields.partNumber));
const Part = Schema.Struct({ PartNumber, ETag: Schema.String });
const ListPartsResult = Schema.Struct({ IsTruncated: Schema.Literals(['true', 'false']), NextPartNumberMarker: Schema.optionalKey(PartNumber), Part: Part.pipe(Schema.fieldsAssign({ Size: Schema.FiniteFromString }), Schema.Array) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeListPartsResult = Schema.decodeUnknownEffect(ListPartsResult);
const encodeParts = Schema.toEncoderXml(Schema.Array(Part), { rootName: 'CompleteMultipartUpload', arrayItemName: 'Part', pretty: false });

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
    const { UploadPart, PutObject, CompleteMultipartUpload, CreateMultipartUpload, ListParts, AbortMultipartUpload } = PresignedUrl.Upload.cases;
    const client = (yield* HttpClient.HttpClient).pipe(HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: retry }), HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
    const send = (request: typeof PresignedUrl.Upload.Type, body: HttpBody.HttpBody = HttpBody.empty) => Effect.flatMap(sign(request), ({ method, url, headers }) => client.execute(HttpClientRequest.make(method)(url).pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers))));
    const unavailable = (cause?: unknown) => ObjectStorageError.of({ _tag: 'Unavailable', cause }, 'put', key);
    const decodeResponse =
        <A>(decode: (element: Xml.Element) => Effect.Effect<A, unknown>) =>
        ({ text }: HttpClientResponse.HttpClientResponse) =>
            text.pipe(Effect.map(Xml.parse), Effect.flatMap(Effect.fromResult), Effect.flatMap(decode), Effect.mapError(unavailable));
    const chunk = PresignedUrl.partSize(file.size, partSize);
    const count = Math.ceil(file.size / chunk);
    const slice = (partNumber: number) => file.slice((partNumber - 1) * chunk, partNumber * chunk);
    const whole = { uploaded: ByteSize.bytes(file.size), uploadId: Option.none<string>() };
    return yield* file.size === 0 || (resume === undefined && file.size <= chunk)
        ? send(PutObject.make({ key }), HttpBody.raw(file)).pipe(Effect.as(whole), Stream.fromEffect, Stream.prepend([{ ...whole, uploaded: ByteSize.zero }]), Effect.succeed)
        : Effect.acquireRelease(
              UndefinedOr.match(resume, {
                  onUndefined: () =>
                      send(CreateMultipartUpload.make({ key })).pipe(
                          Effect.flatMap(decodeResponse((element) => Xml.child(element, 'UploadId').pipe(Option.map(Xml.text), Option.filter(String.isNonEmpty), Effect.fromOption))),
                          Effect.map((uploadId) => ({ uploadId, held: Array.empty<(typeof ListPartsResult.Type)['Part'][number]>() })),
                      ),
                  onDefined: (uploadId) =>
                      Stream.paginate(undefined, (partNumberMarker: number | undefined) =>
                          send(ListParts.make({ key, uploadId, partNumberMarker })).pipe(
                              Effect.flatMap(decodeResponse((element) => decodeListPartsResult({ ...fields(element), Part: Xml.children(element, 'Part').map(fields) }))),
                              Effect.map((page) => [page.Part, page.IsTruncated === 'true' ? Option.fromUndefinedOr(page.NextPartNumberMarker) : Option.none()] as const),
                          ),
                      ).pipe(
                          Stream.filter((part) => part.PartNumber <= count && part.Size === slice(part.PartNumber).size),
                          Stream.runCollect,
                          Effect.map((held) => ({ uploadId, held })),
                      ),
              }),
              ({ uploadId }, exit) => (abortOnError && Exit.isFailure(exit) ? Effect.ignore(send(AbortMultipartUpload.make({ key, uploadId }))) : Effect.void),
          ).pipe(
              Effect.map(({ uploadId, held }) => {
                  const listed = new Set(held.map(Struct.get('PartNumber')));
                  return Stream.fromIterable(Array.range(1, count).filter((partNumber) => !listed.has(partNumber))).pipe(
                      Stream.mapEffect(
                          (partNumber) => {
                              const part = slice(partNumber);
                              return send(UploadPart.make({ key, uploadId, partNumber }), HttpBody.raw(part)).pipe(
                                  Effect.flatMap(({ headers }) => Effect.fromOption(Headers.get(headers, 'etag'), unavailable)),
                                  Effect.map((etag) => ({ PartNumber: partNumber, ETag: etag, Size: part.size })),
                              );
                          },
                          { concurrency, unordered: true },
                      ),
                      Stream.scan(
                          () => ({ parts: Chunk.fromIterable(held), uploaded: Number.sumAll(held.map(Struct.get('Size'))) }),
                          ({ parts, uploaded }, part) => ({ parts: Chunk.append(parts, part), uploaded: uploaded + part.Size }),
                      ),
                      Stream.tap(({ parts }) =>
                          Chunk.size(parts) === count
                              ? encodeParts(Array.sortWith(Chunk.toReadonlyArray(parts), Struct.get('PartNumber'), Number.Order)).pipe(
                                    Effect.orDie,
                                    Effect.flatMap((body) => send(CompleteMultipartUpload.make({ key, uploadId }), HttpBody.text(body, 'application/xml'))),
                                )
                              : Effect.void,
                      ),
                      Stream.map(({ uploaded }) => ({ uploaded: ByteSize.bytes(uploaded), uploadId: Option.some(uploadId) })),
                  );
              }),
          );
}, Stream.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { uploadObject };
