import { EventSource } from '@rasm/http/event-source';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Problem } from '@rasm/http/message/problem';
import { Array, BigInt, ByteSize, Effect, Filter, Function, Match, Option, Predicate, type Record, Result, type Schedule, Schema, SchemaTransformation, Stream, String, UndefinedOr } from 'effect';
import { Sse } from 'effect/encoding';
import { Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, type HttpClientResponse, HttpIncomingMessage, HttpMethod, HttpRouter, HttpServerError, type HttpServerRequest, HttpServerResponse, type HttpStatus } from 'effect/http';
import { HttpApiSchema } from 'effect/http-api';
import { Host } from 'effect/net';
import { MIMEType } from 'whatwg-mimetype';
import { ProtocolBinding } from '#/bindings/protocol';
import { CloudEventError } from '#/errors';
import type { CloudEvent } from '#/event';
import type { EventFormat } from '#/format';
import { JsonFormat } from '#/formats/json';
import { ProtobufFormat } from '#/formats/protobuf';

// --- [TYPES] ---------------------------------------------------------------------------

type Message<A> = readonly [event: CloudEvent, format?: undefined] | readonly [value: A, format: EventFormat<A>];

interface DecodeOptions {
    readonly maxBodySize?: ByteSize.ByteSize | undefined;
    readonly formats?: readonly EventFormat[] | undefined;
    readonly batchFormats?: readonly EventFormat<readonly CloudEvent[]>[] | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const structuredFormats: readonly EventFormat[] = [JsonFormat.event, ProtobufFormat.event];
const batchedFormats: readonly EventFormat<readonly CloudEvent[]>[] = [JsonFormat.batch, ProtobufFormat.batch];
const problemStatus = { Malformed: 'BadRequest', UnsupportedMediaType: 'UnsupportedMediaType', UnknownEventType: 'BadRequest', PayloadTooLarge: 'PayloadTooLarge' } as const satisfies Record<CloudEventError['reason']['_tag'], HttpStatus.Literal>;
const eventStream = { contentType: `${HttpApiSchema.StreamSse({ events: Sse.Event }).contentType}; charset=${new TextEncoder().encoding}`, headers: { 'cache-control': Schema.encodeSync(CacheControl)({ 'no-cache': true, 'no-transform': true }) } };

// --- [MODELS] --------------------------------------------------------------------------

const RequestRate = Schema.String.check(Schema.isPattern(/^[1-9]\d*$/v)).pipe(Schema.decodeTo(Schema.Int.check(Schema.isGreaterThan(0)), SchemaTransformation.numberFromString));
const AllowedRate = Schema.Union([Schema.Literal('*'), RequestRate]);

const Allow = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.Literals([...HttpMethod.all])), SchemaTransformation.transform({ decode: (text): readonly HttpMethod.HttpMethod[] => text.split(',').map(String.trim).filter(HttpMethod.isHttpMethod), encode: (methods) => methods.join(', ') })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = <A>(...[value, format]: Message<A>): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly body: HttpBody.HttpBody }, CloudEventError> =>
    Result.map(
        format === undefined ? ProtocolBinding.http.encode(value) : Result.map(format.encode(value), (wire) => ({ headers: { 'content-type': format.mediaType }, body: Option.some(wire) })),
        ({ headers, body }: { readonly headers: Record.ReadonlyRecord<string, string>; readonly body: Option.Option<string | Uint8Array> }) => ({
            headers,
            body: Option.match(body, { onNone: () => HttpBody.empty, onSome: (wire) => (Predicate.isString(wire) ? HttpBody.text(wire, headers['content-type']) : HttpBody.uint8Array(wire, headers['content-type'])) }),
        }),
    );

const readBody = <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, maxBodySize: ByteSize.ByteSize | undefined): Effect.Effect<Uint8Array, E | CloudEventError> =>
    UndefinedOr.match(maxBodySize, {
        onUndefined: () => Effect.map(message.arrayBuffer, (buffer) => new Uint8Array(buffer)),
        onDefined: Effect.fnUntraced(function* (limit: ByteSize.ByteSize) {
            const refuse = (size: ByteSize.ByteSize) => (ByteSize.isGreaterThan(size, limit) ? CloudEventError.of({ _tag: 'PayloadTooLarge', size: Option.some(size), limit }, 'body') : Effect.void);
            yield* refuse(
                Headers.get(message.headers, 'content-length').pipe(
                    Option.flatMap(BigInt.fromString),
                    Option.flatMap(ByteSize.fromInput),
                    Option.getOrElse(() => ByteSize.zero),
                ),
            );
            const bytes = new Uint8Array(
                yield* message.arrayBuffer.pipe(
                    Effect.provideService(HttpIncomingMessage.MaxBodySize, limit),
                    Effect.catchIf((error) => HttpServerError.isHttpServerError(error) && Predicate.isTagged(error.reason, 'RequestParseError') && error.reason.reason === 'BodyTooLarge', CloudEventError.from({ _tag: 'PayloadTooLarge', size: Option.none(), limit }, 'body')),
                ),
            );
            yield* refuse(ByteSize.bytes(bytes.byteLength));
            return bytes;
        }),
    });

const structured = <A, E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, formats: readonly EventFormat<A>[], maxBodySize: ByteSize.ByteSize | undefined): Effect.Effect<A, E | CloudEventError> => {
    const received = Headers.get(message.headers, 'content-type');
    return received.pipe(
        Option.flatMapNullishOr((type) => MIMEType.parse(type)?.essence),
        Option.flatMap((essence) => Array.findFirst(formats, (format) => format.mediaType === essence)),
        Option.match({ onNone: () => Effect.fail(CloudEventError.of({ _tag: 'UnsupportedMediaType', received, expected: formats.map((format) => format.mediaType) }, 'content-type')), onSome: (format) => Effect.flatMap(readBody(message, maxBodySize), (bytes) => Effect.fromResult(format.decode(bytes))) }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const HttpBinding = {
    RequestRate,
    AllowedRate,
    Origin: Schema.Trim.pipe(Schema.decodeTo(Schema.DomainNameFromString), Schema.check(Schema.makeFilter((name) => name !== '.', { expected: 'domain name below the root' })), Schema.decodeTo(Schema.toType(Schema.DomainName), SchemaTransformation.transform({ decode: Host.toRelative, encode: Function.identity }))),
    ValidationRequest: Schema.Struct({ 'webhook-request-origin': Schema.optional(Schema.String), 'webhook-request-rate': Schema.optional(RequestRate.pipe(Schema.catchDecoding(() => Effect.succeedNone))), 'webhook-request-callback': Schema.optional(Schema.String) }),
    ValidationResponse: Schema.Struct({ 'webhook-allowed-origin': Schema.optional(Schema.String), 'webhook-allowed-rate': Schema.optional(AllowedRate), allow: Schema.optional(Allow) }),

    request: <A>(request: HttpClientRequest.HttpClientRequest, ...message: Message<A>) => Result.map(encode(...message), ({ headers, body }) => request.pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers))),
    response: <A>(response: HttpServerResponse.HttpServerResponse, ...message: Message<A>) => Result.map(encode(...message), ({ headers, body }) => response.pipe(HttpServerResponse.setBody(body), HttpServerResponse.setHeaders(headers))),
    send: <A>(request: HttpClientRequest.HttpClientRequest, ...message: Message<A>): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> => HttpBinding.request(request, ...message).pipe(Effect.fromResult, Effect.flatMap(HttpClient.execute)),

    decode: <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<CloudEvent, E | CloudEventError> =>
        Match.value(ProtocolBinding.http.mode(message.headers)).pipe(
            Match.when('Binary', () => Effect.flatMap(readBody(message, options?.maxBodySize), (bytes) => Effect.fromResult(ProtocolBinding.http.decode(message.headers, bytes)))),
            Match.orElse(() => structured(message, options?.formats ?? structuredFormats, options?.maxBodySize)),
        ),
    decodeAny: <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<readonly CloudEvent[], E | CloudEventError> =>
        Match.value(ProtocolBinding.http.mode(message.headers)).pipe(
            Match.when('Batched', () => structured(message, options?.batchFormats ?? batchedFormats, options?.maxBodySize)),
            Match.orElse(() => Effect.map(HttpBinding.decode(message, options), Array.of)),
        ),

    route: <A, E, R>(path: HttpRouter.PathInput, handle: (event: CloudEvent) => Effect.Effect<A, E, R>, options?: DecodeOptions & Parameters<typeof HttpRouter.route>[3]) =>
        HttpRouter.route(
            'POST',
            path,
            (request: HttpServerRequest.HttpServerRequest) =>
                HttpBinding.decodeAny(request, options).pipe(
                    Effect.flatMap(Effect.forEach(handle)),
                    Effect.map(Array.findFirst(Option.liftPredicate(HttpServerResponse.isHttpServerResponse))),
                    Effect.map(Option.getOrElse(() => HttpServerResponse.empty())),
                    Problem.respond<E | CloudEventError | HttpServerError.HttpServerError, Exclude<E | HttpServerError.HttpServerError, CloudEventError>>((error) => Filter.instanceOf(CloudEventError)(error).pipe(Result.map((held) => Problem.blank(problemStatus[held.reason._tag], { detail: held.message })))),
                ),
            options,
        ),

    sse: {
        encode: <E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Stream.Stream<string, E | CloudEventError, R> =>
            events.pipe(
                Stream.mapEffect((event) =>
                    JsonFormat.event.encode(event).pipe(
                        Result.map((data): Sse.Event => ({ _tag: 'Event', id: event.id, event: event.type, data })),
                        Effect.fromResult,
                    ),
                ),
                Stream.pipeThroughChannel(Sse.encode<E | CloudEventError, unknown>()),
            ),
        decode: <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError, R> =>
            EventSource.parse(chunks, options).pipe(
                Stream.filterMap(Filter.tagged('Event')),
                Stream.mapEffect((event) => Effect.fromResult(JsonFormat.event.decode(event.data))),
            ),
        response: <E = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry>): HttpServerResponse.HttpServerResponse => HttpServerResponse.stream(Stream.encodeText(HttpBinding.sse.encode(events)), eventStream),
        client: (request: HttpClientRequest.HttpClientRequest, schedule: Schedule.Schedule<unknown, HttpClientError.HttpClientError | Sse.SseError>, options?: Sse.DecodeOptions) => EventSource.stream(request, schedule, options).pipe(Stream.mapEffect((event) => Effect.fromResult(JsonFormat.event.decode(event.data)))),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpBinding };
