import { Array, ByteSize, Chunk, Effect, Exit, Number, Option, Predicate, Record, Result, Schedule, Schema, SchemaTransformation, Stream, Struct, type Types, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse } from 'effect/http';
import { ObjectStorageError } from '#/errors';
import { Presigned } from '#/presigned';

// --- [MODELS] --------------------------------------------------------------------------

const PartNumber = Schema.FiniteFromString.pipe(Schema.decodeTo(Presigned.UploadRequest.cases.UploadPart.fields.partNumber));
class Part extends Schema.Opaque<Part>()(Schema.Struct({ partNumber: PartNumber, etag: Schema.String, size: Schema.FiniteFromString }).pipe(Schema.encodeKeys({ partNumber: 'PartNumber', etag: 'ETag', size: 'Size' }))) {}
const Listing = Schema.Struct({
    truncated: Schema.Literals(['true', 'false']).pipe(Schema.decodeTo(Schema.Boolean, SchemaTransformation.transform({ decode: (flag) => flag === 'true', encode: (truncated) => (truncated ? 'true' : 'false') }))),
    marker: Schema.optionalKey(PartNumber),
    parts: Schema.Array(Part),
}).pipe(Schema.encodeKeys({ truncated: 'IsTruncated', marker: 'NextPartNumberMarker', parts: 'Part' }));
const Initiated = Schema.Struct({ uploadId: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ uploadId: 'UploadId' }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const fields = ({ children }: Xml.Element) => Record.fromEntries(Array.filterMap(children, (child) => (Predicate.isString(child) ? Result.failVoid : Result.succeed([child.name, child.children.filter(Predicate.isString).join('').trim()] as const))));

const uploadObject = Effect.fnUntraced(function* <E = never, R = never>({
    key,
    file,
    sign,
    concurrency,
    partSize = Presigned.multipart.partSize,
    retry = Schedule.exponential('250 millis').pipe(Schedule.jittered, Schedule.upTo({ times: 3 })),
    resume,
    abortOnError = resume === undefined,
}: {
    readonly key: string;
    readonly file: Blob;
    readonly sign: (request: typeof Presigned.UploadRequest.Type) => Effect.Effect<Presigned, E, R>;
    readonly concurrency?: Types.Concurrency | undefined;
    readonly partSize?: ByteSize.ByteSize | undefined;
    readonly retry?: Schedule.Schedule<unknown, HttpClientError.HttpClientError | HttpClientResponse.HttpClientResponse> | undefined;
    readonly resume?: string | undefined;
    readonly abortOnError?: boolean | undefined;
}) {
    const { UploadPart, PutObject, CompleteMultipartUpload, CreateMultipartUpload, ListParts, AbortMultipartUpload } = Presigned.UploadRequest.cases;
    const client = (yield* HttpClient.HttpClient).pipe(HttpClient.filterStatusOk, HttpClient.retryTransient({ schedule: retry }), HttpClient.transformResponse(Effect.provideService(HttpClient.TracerPropagationEnabled, false)));
    const send = (request: typeof Presigned.UploadRequest.Type, body: HttpBody.HttpBody = HttpBody.empty) => sign(request).pipe(Effect.flatMap(({ url, headers }) => client.execute(HttpClientRequest.make(request.method)(url).pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers)))));
    const unavailable = ObjectStorageError.of({ _tag: 'Unavailable' }, 'put', key);
    const answer =
        <A>(root: string, decode: (element: Xml.Element) => Effect.Effect<A, Schema.SchemaError>) =>
        ({ stream }: HttpClientResponse.HttpClientResponse) =>
            stream.pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements([root])), Stream.runHead, Effect.flatMap(Effect.fromOption(unavailable)), Effect.flatMap(decode), Effect.mapError(unavailable));
    const chunk = Math.max(ByteSize.toNumberUnsafe(partSize), ByteSize.toNumberUnsafe(Presigned.multipart.partSize), Math.ceil(file.size / Presigned.multipart.parts));
    const count = Math.ceil(file.size / chunk);
    const slice = (partNumber: number) => file.slice((partNumber - 1) * chunk, partNumber * chunk);
    return yield* file.size === 0 || (resume === undefined && file.size <= chunk)
        ? Effect.succeed(Stream.make({ uploaded: ByteSize.zero, uploadId: Option.none<string>() }).pipe(Stream.concat(Stream.fromEffect(send(PutObject.make({ key }), HttpBody.raw(file)).pipe(Effect.as({ uploaded: ByteSize.bytes(file.size), uploadId: Option.none<string>() }))))))
        : Effect.acquireRelease(
              UndefinedOr.match(resume, {
                  onUndefined: () =>
                      send(CreateMultipartUpload.make({ key })).pipe(
                          Effect.flatMap(answer('InitiateMultipartUploadResult', (element) => Schema.decodeUnknownEffect(Initiated)(fields(element)))),
                          Effect.map(({ uploadId }) => ({ uploadId, held: Array.empty<Part>() })),
                      ),
                  onDefined: (opened) =>
                      Stream.paginate(undefined, (marker: number | undefined) =>
                          send(ListParts.make({ key, uploadId: opened, partNumberMarker: marker })).pipe(
                              Effect.flatMap(answer('ListPartsResult', (element) => Schema.decodeUnknownEffect(Listing)({ ...fields(element), Part: Array.filterMap(element.children, (child) => (Predicate.isString(child) || child.name !== 'Part' ? Result.failVoid : Result.succeed(fields(child)))) }))),
                              Effect.map(({ truncated, marker: next, parts }) => [parts, Option.filter(Option.fromUndefinedOr(next), () => truncated)] as const),
                          ),
                      ).pipe(
                          Stream.filter(({ partNumber, size }) => partNumber <= count && size === slice(partNumber).size),
                          Stream.runCollect,
                          Effect.map((listed) => ({ uploadId: opened, held: listed })),
                      ),
              }),
              (opened, exit) => (abortOnError && Exit.isFailure(exit) ? send(AbortMultipartUpload.make({ key, uploadId: opened.uploadId })).pipe(Effect.ignore) : Effect.void),
          ).pipe(
              Effect.map(({ uploadId, held }) => {
                  const listed = new Set(held.map(Struct.get('partNumber')));
                  const start = { parts: Chunk.fromIterable(held.map(Struct.pick(['partNumber', 'etag']))), uploaded: ByteSize.bytes(Number.sumAll(held.map(Struct.get('size')))) };
                  return Stream.fromIterable(Array.range(1, count).filter((partNumber) => !listed.has(partNumber))).pipe(
                      Stream.mapEffect(
                          (partNumber) => {
                              const part = slice(partNumber);
                              return send(UploadPart.make({ key, uploadId, partNumber }), HttpBody.raw(part)).pipe(
                                  Effect.flatMap((response) => Effect.fromOption(Headers.get(response.headers, 'etag'), unavailable)),
                                  Effect.map((etag) => ({ partNumber, etag, size: part.size })),
                              );
                          },
                          { concurrency, unordered: true },
                      ),
                      Stream.mapAccum(
                          () => start,
                          ({ parts, uploaded }, { size, ...part }) => {
                              const next = { parts: Chunk.append(parts, part), uploaded: ByteSize.sum(uploaded, ByteSize.bytes(size)) };
                              return [next, [next]];
                          },
                      ),
                      Stream.prepend([start]),
                      Stream.mapEffect(({ parts, uploaded }) =>
                          (Chunk.size(parts) === count
                              ? Effect.suspend(() =>
                                    Stream.fromIterable(
                                        Xml.toEvents({
                                            name: 'CompleteMultipartUpload',
                                            attributes: {},
                                            children: Array.sortWith(Chunk.toReadonlyArray(parts), Struct.get('partNumber'), Number.Order).map(({ partNumber, etag }) => ({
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
                                        Effect.orDie,
                                        Effect.flatMap((body) => send(CompleteMultipartUpload.make({ key, uploadId }), HttpBody.text(body, 'application/xml'))),
                                    ),
                                )
                              : Effect.void
                          ).pipe(Effect.as({ uploaded, uploadId: Option.some(uploadId) })),
                      ),
                  );
              }),
          );
}, Stream.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { uploadObject };
