import { Array, ByteSize, Effect, Function, Match, Option, Predicate, Record, Result, Stream, String } from 'effect';
import { Sse } from 'effect/encoding';
import { FetchHttpClient, Headers, HttpBody, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse, HttpIncomingMessage, HttpRouter, HttpServerError, HttpServerRequest, HttpServerResponse, HttpStatus, Url } from 'effect/http';
import { ProtocolBinding } from '#/binding';
import { CloudEventError } from '#/errors';
import { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type Message<A> = readonly [event: CloudEvent, format?: undefined] | readonly [value: A, format: EventFormat<A>];

interface DecodeOptions {
    readonly maxBodySize?: ByteSize.ByteSize | undefined;
    readonly formats?: readonly EventFormat[] | undefined;
    readonly batchFormats?: readonly EventFormat<readonly CloudEvent[]>[] | undefined;
}

interface AbuseProtectionOptions<ECallback = never, RCallback = never> {
    readonly allowedOrigins: '*' | readonly string[] | ((origin: string) => boolean);
    readonly allowedRate?: number | '*' | undefined;
    readonly allowCallback?: boolean | ((callback: URL) => Effect.Effect<boolean, ECallback, RCallback>) | undefined;
    readonly allowMethods?: string | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const POSITIVE_INTEGER = /^[1-9]\d*$/u;
const RATE = /^(?:\*|[1-9]\d*)$/u;
const SINGLE_ORIGIN = /^[^\s,]+$/u;
const PERMITS_POST = /(?:^|,)[ \t]*post[ \t]*(?:,|$)/iu;
const BEARER = /^bearer[ \t]+(?<token>\S+)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const header = (headers: Headers.Headers, name: string): Option.Option<string> => Headers.get(headers, name).pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));

const denied = (subject: string, received: Option.Option<string>) => CloudEventError.of({ _tag: 'AbuseProtectionDenied', received }, subject);

const matching = (pattern: RegExp, subject: string) =>
    Result.liftPredicate(
        (text: string) => pattern.test(text),
        (text) => denied(subject, Option.some(text))(),
    );

const callbackUrl = (callback: string | URL): Result.Result<URL, CloudEventError> =>
    Url.fromString(`${callback}`).pipe(
        Result.filterOrFail((url) => url.protocol === 'https:' || url.protocol === 'http:', Function.constUndefined),
        Result.mapError(denied('webhook-request-callback', Option.some(`${callback}`))),
    );

const encode = <A>(...[value, format]: Message<A>): Result.Result<{ readonly headers: Record.ReadonlyRecord<string, string>; readonly body: HttpBody.HttpBody }, CloudEventError> =>
    Result.map(
        format === undefined ? ProtocolBinding.http.encode(value) : Result.map(format.encode(value), (wire) => ({ headers: { 'content-type': format.mediaType }, body: Option.some(wire) })),
        ({ headers, body }: { readonly headers: Record.ReadonlyRecord<string, string>; readonly body: Option.Option<string | Uint8Array> }) => ({
            headers,
            body: Option.match(body, {
                onNone: () => HttpBody.empty,
                onSome: (wire) => (Predicate.isString(wire) ? HttpBody.text(wire, headers['content-type']) : HttpBody.uint8Array(wire, headers['content-type'])),
            }),
        }),
    );

const execute = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
    const init = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
    return yield* HttpClient.execute(request).pipe(Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' }));
});

const readBody = <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, maxBodySize: ByteSize.ByteSize | undefined): Effect.Effect<Uint8Array, E | CloudEventError> =>
    Option.match(Option.fromUndefinedOr(maxBodySize), {
        onNone: () => Effect.map(message.arrayBuffer, (buffer) => new Uint8Array(buffer)),
        onSome: Effect.fnUntraced(function* (limit: ByteSize.ByteSize) {
            const refuse = (size: ByteSize.ByteSize) => Effect.when(CloudEventError.of({ _tag: 'PayloadTooLarge', size, limit }, 'body')(), Effect.succeed(ByteSize.isGreaterThan(size, limit)));
            yield* refuse(
                header(message.headers, 'content-length').pipe(
                    Option.flatMap(ByteSize.fromString),
                    Option.getOrElse(() => ByteSize.zero),
                ),
            );
            const bytes = new Uint8Array(
                yield* message.arrayBuffer.pipe(
                    Effect.provideService(HttpIncomingMessage.MaxBodySize, limit),
                    Effect.catchIf((error) => HttpServerError.isHttpServerError(error) && error.reason._tag === 'RequestParseError' && error.reason.reason === 'BodyTooLarge', CloudEventError.of({ _tag: 'PayloadTooLarge', size: ByteSize.sum(limit, ByteSize.bytes(1)), limit }, 'body')),
                ),
            );
            yield* refuse(ByteSize.bytes(bytes.byteLength));
            return bytes;
        }),
    });

const structured = <A, E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, formats: readonly EventFormat<A>[], maxBodySize: ByteSize.ByteSize | undefined): Effect.Effect<A, E | CloudEventError> => {
    const received = Headers.get(message.headers, 'content-type');
    return received.pipe(
        Option.flatMap((type) => Array.findFirst(formats, (format) => format.mediaType === CloudEvent.mediaTypeEssence(type))),
        Option.match({
            onNone: () => Effect.fail(CloudEventError.of({ _tag: 'UnsupportedMediaType', received, expected: formats.map((format) => format.mediaType) }, 'content-type')()),
            onSome: (format) => Effect.flatMap(readBody(message, maxBodySize), (bytes) => Effect.fromResult(format.decode(bytes))),
        }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const HttpBinding = {
    request: <A>(request: HttpClientRequest.HttpClientRequest, ...message: Message<A>) => Result.map(encode(...message), ({ headers, body }) => request.pipe(HttpClientRequest.setBody(body), HttpClientRequest.setHeaders(headers))),
    response: <A>(response: HttpServerResponse.HttpServerResponse, ...message: Message<A>) => Result.map(encode(...message), ({ headers, body }) => response.pipe(HttpServerResponse.setBody(body), HttpServerResponse.setHeaders(headers))),
    send: <A>(request: HttpClientRequest.HttpClientRequest, ...message: Message<A>): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> => HttpBinding.request(request, ...message).pipe(Effect.fromResult, Effect.flatMap(execute)),

    decode: <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<CloudEvent, E | CloudEventError> =>
        ProtocolBinding.Mode.matchOrElse(ProtocolBinding.http.mode(message.headers), { Binary: () => Effect.flatMap(readBody(message, options?.maxBodySize), (bytes) => Effect.fromResult(ProtocolBinding.http.decode(message.headers, bytes))) }, () =>
            structured(message, options?.formats ?? [EventFormat.json, EventFormat.protobuf], options?.maxBodySize),
        ),
    decodeAny: <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<readonly CloudEvent[], E | CloudEventError> =>
        ProtocolBinding.Mode.matchOrElse(ProtocolBinding.http.mode(message.headers), { Batched: () => structured(message, options?.batchFormats ?? [EventFormat.jsonBatch, EventFormat.protobufBatch], options?.maxBodySize) }, () => Effect.map(HttpBinding.decode(message, options), Array.of)),

    route: <A, E, R>(path: HttpRouter.PathInput, handle: (event: CloudEvent) => Effect.Effect<A, E, R>, options?: DecodeOptions & Parameters<typeof HttpRouter.route>[3]) =>
        HttpRouter.route(
            'POST',
            path,
            (request: HttpServerRequest.HttpServerRequest) => HttpBinding.decodeAny(request, options).pipe(Effect.flatMap(Effect.forEach(handle)), Effect.map(Array.findFirst(Option.liftPredicate(HttpServerResponse.isHttpServerResponse))), Effect.map(Option.getOrElse(() => HttpServerResponse.empty()))),
            options,
        ),

    abuseProtection: <ECallback = never, RCallback = never, const Global extends boolean = false>(options: AbuseProtectionOptions<ECallback, RCallback> & { readonly global?: Global | undefined }) =>
        HttpRouter.middleware(
            (effect) =>
                Effect.gen(function* () {
                    const request = yield* HttpServerRequest.HttpServerRequest;
                    return yield* request.method === 'OPTIONS' && Headers.has(request.headers, 'webhook-request-origin') ? HttpBinding.handlePreflight(request, options) : effect;
                }),
            { global: options.global },
        ),
    handlePreflight: Effect.fnUntraced(function* <ECallback = never, RCallback = never>(request: HttpServerRequest.HttpServerRequest, options: AbuseProtectionOptions<ECallback, RCallback>) {
        const received = header(request.headers, 'webhook-request-origin');
        const permitted = (origin: string) => (Predicate.isFunction(options.allowedOrigins) ? options.allowedOrigins(origin) : Array.ensure(options.allowedOrigins).some((allowed) => allowed === '*' || allowed === origin));
        const origin = yield* Effect.fromOption(
            Option.filter(received, (value) => SINGLE_ORIGIN.test(value) && permitted(value)),
            denied('webhook-request-origin', received),
        );
        const allowCallback = Predicate.isFunction(options.allowCallback) ? options.allowCallback : () => Effect.succeed(options.allowCallback !== false);
        yield* header(request.headers, 'webhook-request-callback').pipe(
            Option.map((callback) =>
                Effect.fromResult(callbackUrl(callback)).pipe(
                    Effect.flatMap(allowCallback),
                    Effect.filterOrFail(Function.identity, () => denied('webhook-request-callback', Option.some(callback))()),
                ),
            ),
            Effect.transposeOption,
        );
        const rate = yield* header(request.headers, 'webhook-request-rate').pipe(Result.transposeMapOption(matching(POSITIVE_INTEGER, 'webhook-request-rate')), Effect.fromResult);
        const allowedRate = Match.value({ requested: rate.pipe(Option.map(Number), Option.getOrUndefined), cap: options.allowedRate }).pipe(
            Match.when({ cap: '*' }, ({ cap }) => cap),
            Match.when({ requested: Predicate.isNumber, cap: Predicate.isNumber }, ({ requested, cap }) => Math.min(requested, cap)),
            Match.orElse(({ requested, cap }) => requested ?? cap),
        );
        return HttpServerResponse.empty({
            status: HttpStatus.fromLiteral('OK'),
            headers: { 'webhook-allowed-origin': origin, allow: options.allowMethods ?? 'POST', ...Record.getSomes({ 'webhook-allowed-rate': Option.map(Option.fromUndefinedOr(allowedRate), (value) => `${value}`) }) },
        });
    }),
    extractAccessToken: (request: HttpServerRequest.HttpServerRequest): Option.Option<string> =>
        header(request.headers, 'authorization').pipe(
            Option.flatMap((authorization) => Option.fromUndefinedOr(BEARER.exec(authorization)?.groups?.['token'])),
            Option.orElse(() =>
                HttpServerRequest.toURL(request).pipe(
                    Option.flatMap((url) => Option.fromNullishOr(url.searchParams.get('access_token'))),
                    Option.filter(String.isNonEmpty),
                ),
            ),
        ),
    preflight: Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest, options: { readonly origin: string; readonly requestRate?: number | undefined; readonly callbackUrl?: string | URL | undefined }) {
        const origin = yield* Effect.fromResult(matching(SINGLE_ORIGIN, 'webhook-request-origin')(String.trim(options.origin)));
        const rate = yield* Option.fromUndefinedOr(options.requestRate).pipe(
            Option.map((value) => `${value}`),
            Result.transposeMapOption(matching(POSITIVE_INTEGER, 'webhook-request-rate')),
            Effect.fromResult,
        );
        const callback = yield* Option.fromUndefinedOr(options.callbackUrl).pipe(Result.transposeMapOption(callbackUrl), Effect.fromResult);
        const outgoing = request.pipe(HttpClientRequest.setMethod('OPTIONS'), HttpClientRequest.setHeaders(Record.getSomes({ 'webhook-request-origin': Option.some(origin), 'webhook-request-rate': rate, 'webhook-request-callback': Option.map(callback, (url) => url.href) })));
        const response = yield* execute(outgoing).pipe(
            Effect.flatMap(HttpClientResponse.filterStatusOk),
            Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response: { status } }) => Effect.fail(denied('preflight', Option.some(`${status}`))())),
        );
        const redirected = Option.exists(Option.all([HttpClientRequest.toUrl(outgoing), Result.getSuccess(Url.fromString(response.url))]), ([sent, answered]) => Url.setHash(sent, '').href !== Url.setHash(answered, '').href);
        yield* Effect.when(denied('preflight', Option.some(response.url))(), Effect.succeed(redirected));
        const allowedOrigin = header(response.headers, 'webhook-allowed-origin');
        const allow = header(response.headers, 'allow');
        yield* Effect.when(
            denied('allow', allow)(),
            allow.pipe(
                Option.exists((methods) => !PERMITS_POST.test(methods)),
                Effect.succeed,
            ),
        );
        return {
            allowedOrigin: yield* Effect.fromOption(
                Option.filter(allowedOrigin, (value) => value === '*' || value === origin),
                denied('webhook-allowed-origin', allowedOrigin),
            ),
            allowedRate: yield* header(response.headers, 'webhook-allowed-rate').pipe(
                Result.transposeMapOption((text) => matching(RATE, 'webhook-allowed-rate')(text).pipe(Result.map((value) => (value === '*' ? value : Number(value))))),
                Effect.fromResult,
            ),
            allow,
        };
    }),

    sse: {
        encode: <E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Stream.Stream<string, E | CloudEventError, R> =>
            events.pipe(
                Stream.mapEffect((event) =>
                    EventFormat.json.encode(event).pipe(
                        Result.map((data): Sse.Event => ({ _tag: 'Event', id: event.id, event: event.type, data })),
                        Effect.fromResult,
                    ),
                ),
                Stream.pipeThroughChannel(Sse.encode<E | CloudEventError, unknown>()),
            ),
        decode: <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError | Sse.Retry, R> =>
            chunks.pipe(
                Stream.pipeThroughChannel(Sse.decode<E, unknown>(options)),
                Stream.mapEffect((event) => Effect.fromResult(EventFormat.json.decode(event.data))),
            ),
        response: <E = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry>): HttpServerResponse.HttpServerResponse => HttpServerResponse.stream(Stream.encodeText(HttpBinding.sse.encode(events)), { contentType: 'text/event-stream; charset=utf-8', headers: { 'cache-control': 'no-cache, no-transform' } }),
        client: (request: HttpClientRequest.HttpClientRequest, options?: { readonly decodeOptions?: Sse.DecodeOptions | undefined; readonly reconnect?: boolean | undefined }): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError | Sse.Retry, HttpClient.HttpClient> =>
            request.pipe(
                HttpClientRequest.accept('text/event-stream'),
                HttpClient.execute,
                Effect.flatMap(HttpClientResponse.filterStatusOk),
                HttpClientResponse.stream,
                Stream.decodeText,
                (text) => HttpBinding.sse.decode(text, options?.decodeOptions),
                Stream.catchTag('Retry', (retry) => (options?.reconnect === true ? retry.duration.pipe(Effect.sleep, Effect.as(HttpBinding.sse.client(HttpClientRequest.setHeaders(request, Record.getSomes({ 'last-event-id': Option.fromUndefinedOr(retry.lastEventId) })), options)), Stream.unwrap) : Stream.fail(retry))),
            ),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpBinding };
