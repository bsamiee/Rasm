import { ByteSize, Effect, Match, Option, pipe, Predicate, type Redacted, Result, type SchemaAST, Stream, String, Struct } from 'effect';
import { Sse } from 'effect/encoding';
import { FetchHttpClient, Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse, HttpIncomingMessage, HttpRouter, HttpServerError, HttpServerRequest, HttpServerResponse, HttpStatus, Url } from 'effect/http';
import { ProtocolBinding } from '#/binding';
import type { EventCatalog } from '#/catalog';
import { CloudEventError } from '#/error';
import type { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type HttpFormatName = (typeof FORMAT_NAMES)[number];
type CatalogDefinitions = Parameters<typeof EventCatalog.make>[0];
type CatalogHandlers<Defs extends CatalogDefinitions> = Parameters<EventCatalog<Defs>['handle']>[0];

interface EncodeRequestOptions {
    readonly method?: 'POST' | 'PUT' | 'PATCH' | undefined;
    readonly mode?: 'binary' | 'structured' | undefined;
    readonly format?: HttpFormatName | undefined;
    readonly headers?: Headers.Input | undefined;
    readonly bearerToken?: string | Redacted.Redacted | undefined;
}

interface EncodeResponseOptions {
    readonly status?: number | undefined;
    readonly mode?: 'binary' | 'structured' | undefined;
    readonly format?: HttpFormatName | undefined;
    readonly headers?: Headers.Input | undefined;
}

interface DecodeOptions {
    readonly maxBodySize?: ByteSize.Input | undefined;
}

interface AbuseProtectionOptions<ECallback = never, RCallback = never> {
    readonly allowedOrigins: '*' | readonly string[] | ((origin: string) => boolean);
    readonly allowedRate?: number | '*' | undefined;
    readonly allowCallback?: boolean | ((callback: URL) => Effect.Effect<boolean, ECallback, RCallback>) | undefined;
    readonly allowMethods?: string | undefined;
}

interface SseClientOptions {
    readonly lastEventId?: string | undefined;
    readonly bearerToken?: string | Redacted.Redacted | undefined;
    readonly headers?: Headers.Input | undefined;
    readonly decodeOptions?: Sse.DecodeOptions | undefined;
    readonly reconnect?: boolean | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORMAT_NAMES = ['json', 'protobuf'] as const;
const FORMATS = Struct.pick(EventFormat, FORMAT_NAMES);

const SUPPORTED_MEDIA_TYPES = FORMAT_NAMES.map((format) => FORMATS[format].mediaType).join(', ');
const SUPPORTED_BATCH_MEDIA_TYPES = FORMAT_NAMES.map((format) => FORMATS[format].batchMediaType).join(', ');
const UNSIGNED_INT_PATTERN = /^\d+$/u;
const POSITIVE_INT_PATTERN = /^[1-9]\d*$/u;
const INVALID_ORIGIN_PATTERN = /[\s,]/u;
const BEARER_PATTERN = /^bearer[ \t]+(?<token>\S+)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const allowsPost = (headerValue: string) => headerValue.split(',').some((method) => String.toUpperCase(String.trim(method)) === 'POST');

const getTrimmedHeader = (headers: Headers.Headers, key: string): Option.Option<string> => pipe(Headers.get(headers, key), Option.map(String.trim), Option.filter(String.isNonEmpty));

const withBearerToken =
    (token: string | Redacted.Redacted | undefined) =>
    (request: HttpClientRequest.HttpClientRequest): HttpClientRequest.HttpClientRequest =>
        token === undefined ? request : HttpClientRequest.bearerToken(request, token);

const parseCallbackUrl = (origin: Option.Option<string>, input: string | URL): Result.Result<URL, CloudEventError> => {
    const parsed = Predicate.isString(input) ? Result.mapError(Url.fromString(input), CloudEventError.abuseProtectionDenied(origin, 'invalid WebHook-Request-Callback URL')) : Result.succeed(input);
    return Result.flatMap(parsed, (url) => (url.protocol === 'https:' || url.protocol === 'http:' ? Result.succeed(url) : Result.fail(CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Callback must use http or https scheme')())));
};

const parseByteLimit = (limitInput: ByteSize.Input) =>
    ByteSize.fromInput(limitInput).pipe(
        Option.flatMap((byteSize) => Option.map(ByteSize.toNumber(byteSize), (numeric) => [byteSize, numeric] as const)),
        Effect.fromOption(CloudEventError.invalidAttribute('maxBodySize', 'must be a non-negative safe integer byte size')),
    );

const readLimitedBody = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, limitInput: ByteSize.Input): Effect.fn.Return<Uint8Array, E | CloudEventError> {
    const [parsedLimit, limit] = yield* parseByteLimit(limitInput);
    const declaredLength = pipe(
        getTrimmedHeader(message.headers, 'content-length'),
        Option.filter((value) => UNSIGNED_INT_PATTERN.test(value)),
        Option.map((value) => Number.parseInt(value, 10)),
    );
    yield* declaredLength.pipe(
        Option.filter((length) => length > limit),
        Option.match({ onNone: () => Effect.void, onSome: (length) => CloudEventError.payloadTooLarge(length, limit)() }),
    );
    const buffer = yield* message.arrayBuffer.pipe(
        Effect.provideService(HttpIncomingMessage.MaxBodySize, parsedLimit),
        Effect.mapError((error): E | CloudEventError => (HttpServerError.isHttpServerError(error) && error.reason._tag === 'RequestParseError' && error.reason.reason === 'BodyTooLarge' ? CloudEventError.payloadTooLarge(limit + 1, limit)(error) : error)),
    );
    const bytes = new Uint8Array(buffer);
    return yield* Effect.succeed(bytes).pipe(
        Effect.filterOrFail(
            (data) => data.byteLength <= limit,
            (data) => CloudEventError.payloadTooLarge(data.byteLength, limit)(),
        ),
    );
});

const readBoundedBody = <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, maxBodySize: ByteSize.Input | undefined): Effect.Effect<Uint8Array, E | CloudEventError> =>
    Option.fromUndefinedOr(maxBodySize).pipe(
        Option.match({
            onNone: () => Effect.map(message.arrayBuffer, (buffer) => new Uint8Array(buffer)),
            onSome: (limitInput) => readLimitedBody(message, limitInput),
        }),
    );

const decodeStructured = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, contentType: Option.Option<string>, options?: DecodeOptions): Effect.fn.Return<CloudEvent, E | CloudEventError> {
    const entry = yield* pipe(
        contentType,
        Option.flatMap(EventFormat.byMediaType),
        Option.filter((candidate) => !candidate.batched),
        Effect.fromOption(CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)),
    );
    const bytes = yield* readBoundedBody(message, options?.maxBodySize);
    return yield* Effect.fromResult(entry.format.decode(bytes));
});

const decode = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.fn.Return<CloudEvent, E | CloudEventError> {
    const contentType = Headers.get(message.headers, 'content-type');
    return yield* Match.value(ProtocolBinding.detectMode(message.headers, ProtocolBinding.configs.http)).pipe(
        Match.when('batched', () => CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)()),
        Match.when('unknown', () =>
            Option.match(contentType, {
                onSome: () => CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)(),
                onNone: () => CloudEventError.invalidEnvelope('http', 'incoming HTTP message is neither binary nor structured CloudEvent')(),
            }),
        ),
        Match.when('binary', () => readBoundedBody(message, options?.maxBodySize).pipe(Effect.flatMap((bytes) => Effect.fromResult(ProtocolBinding.decodeBinary(ProtocolBinding.configs.http, message.headers, bytes))))),
        Match.when('structured', () => decodeStructured(message, contentType, options)),
        Match.exhaustive,
    );
});

const decodeBatch = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.fn.Return<readonly CloudEvent[], E | CloudEventError> {
    const contentType = Headers.get(message.headers, 'content-type');
    const matched = yield* pipe(
        contentType,
        Option.flatMap(EventFormat.byMediaType),
        Option.filter((entry) => entry.batched),
        Effect.fromOption(CloudEventError.unsupportedMediaType(contentType, SUPPORTED_BATCH_MEDIA_TYPES)),
    );
    const bytes = yield* readBoundedBody(message, options?.maxBodySize);
    return yield* Effect.fromResult(matched.format.decodeBatch(bytes));
});

const decodeAny = <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<readonly CloudEvent[], E | CloudEventError> =>
    ProtocolBinding.detectMode(message.headers, ProtocolBinding.configs.http) === 'batched' ? decodeBatch(message, options) : Effect.map(decode(message, options), (event) => [event]);

const encodeRequest = (url: string | URL, event: CloudEvent, options?: EncodeRequestOptions): Result.Result<HttpClientRequest.HttpClientRequest, CloudEventError> => {
    const base = HttpClientRequest.make(options?.method ?? 'POST')(url, { headers: options?.headers }).pipe(withBearerToken(options?.bearerToken));
    const encodeStructured = () => {
        const format = FORMATS[options?.format ?? 'json'];
        return Result.map(format.encode(event), (bytes) => HttpClientRequest.bodyUint8Array(base, bytes, format.mediaType));
    };
    const encodeBinary = () =>
        Result.map(ProtocolBinding.encodeBinary(ProtocolBinding.configs.http, event), ({ headers, body }) => {
            const withHeaders = HttpClientRequest.setHeaders(base, headers);
            return Option.match(body, {
                onNone: () => withHeaders,
                onSome: (bytes) => HttpClientRequest.bodyUint8Array(withHeaders, bytes, headers['content-type']),
            });
        });
    return options?.mode === 'structured' ? encodeStructured() : encodeBinary();
};

const encodeBatchRequest = (url: string | URL, events: readonly CloudEvent[], options?: Omit<EncodeRequestOptions, 'mode'>): Result.Result<HttpClientRequest.HttpClientRequest, CloudEventError> => {
    const format = FORMATS[options?.format ?? 'json'];
    const base = HttpClientRequest.make(options?.method ?? 'POST')(url, { headers: options?.headers }).pipe(withBearerToken(options?.bearerToken));
    return Result.map(format.encodeBatch(events), (bytes) => HttpClientRequest.bodyUint8Array(base, bytes, format.batchMediaType));
};

const encodeResponse = (event: CloudEvent, options?: EncodeResponseOptions): Result.Result<HttpServerResponse.HttpServerResponse, CloudEventError> => {
    const encodeStructured = () => {
        const format = FORMATS[options?.format ?? 'json'];
        return Result.map(format.encode(event), (bytes) => HttpServerResponse.uint8Array(bytes, { status: options?.status, contentType: format.mediaType, headers: options?.headers }));
    };
    const encodeBinary = () =>
        Result.map(ProtocolBinding.encodeBinary(ProtocolBinding.configs.http, event), ({ headers, body }) => {
            const mergedHeaders = Headers.setAll(Headers.fromInput(options?.headers), headers);
            return Option.match(body, {
                onNone: () => HttpServerResponse.empty({ status: options?.status ?? HttpStatus.fromLiteral('OK'), headers: mergedHeaders }),
                onSome: (bytes) => HttpServerResponse.uint8Array(bytes, { status: options?.status, contentType: headers['content-type'], headers: mergedHeaders }),
            });
        });
    return options?.mode === 'structured' ? encodeStructured() : encodeBinary();
};

const encodeBatchResponse = (events: readonly CloudEvent[], options?: Omit<EncodeResponseOptions, 'mode'>): Result.Result<HttpServerResponse.HttpServerResponse, CloudEventError> => {
    const format = FORMATS[options?.format ?? 'json'];
    return Result.map(format.encodeBatch(events), (bytes) =>
        HttpServerResponse.uint8Array(bytes, {
            status: options?.status,
            contentType: format.batchMediaType,
            headers: options?.headers,
        }),
    );
};

const executeNoRedirects = Effect.fnUntraced(function* (request: HttpClientRequest.HttpClientRequest) {
    const existingInit = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
    return yield* HttpClient.execute(request).pipe(Effect.provideService(FetchHttpClient.RequestInit, { ...Option.getOrUndefined(existingInit), redirect: 'manual' }));
});

const send = (url: string | URL, event: CloudEvent, options?: EncodeRequestOptions): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> => encodeRequest(url, event, options).pipe(Effect.fromResult, Effect.flatMap(executeNoRedirects));

const sendBatch = (url: string | URL, events: readonly CloudEvent[], options?: Omit<EncodeRequestOptions, 'mode'>): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> =>
    encodeBatchRequest(url, events, options).pipe(Effect.fromResult, Effect.flatMap(executeNoRedirects));

const validatePreflightCallback = Effect.fnUntraced(function* <ECallback, RCallback>(origin: Option.Option<string>, callbackText: string, allowCallback: AbuseProtectionOptions<ECallback, RCallback>['allowCallback']): Effect.fn.Return<void, CloudEventError | ECallback, RCallback> {
    const parsedCallback = yield* Effect.fromResult(parseCallbackUrl(origin, callbackText));
    yield* Match.value(allowCallback).pipe(
        Match.when(false, () => CloudEventError.abuseProtectionDenied(origin, 'callback URL handshakes are not permitted')()),
        Match.when(Predicate.isFunction, (check) => Effect.flatMap(check(parsedCallback), (permitted) => (permitted ? Effect.void : CloudEventError.abuseProtectionDenied(origin, 'callback URL rejected by policy')()))),
        Match.orElse(() => Effect.void),
    );
});

const handlePreflight = Effect.fnUntraced(function* <ECallback = never, RCallback = never>(request: HttpServerRequest.HttpServerRequest, options: AbuseProtectionOptions<ECallback, RCallback>): Effect.fn.Return<HttpServerResponse.HttpServerResponse, CloudEventError | ECallback, RCallback> {
    const originValue = yield* Effect.fromOption(getTrimmedHeader(request.headers, 'webhook-request-origin'), CloudEventError.abuseProtectionDenied(Option.none(), 'missing WebHook-Request-Origin header'));
    const origin = Option.some(originValue);
    yield* INVALID_ORIGIN_PATTERN.test(originValue) ? CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Origin must be a single origin value')() : Effect.void;
    const allowed = options.allowedOrigins === '*' || (Predicate.isFunction(options.allowedOrigins) ? options.allowedOrigins(originValue) : options.allowedOrigins.includes('*') || options.allowedOrigins.includes(originValue));
    yield* allowed ? Effect.void : CloudEventError.abuseProtectionDenied(origin, 'origin is not allowed')();
    yield* Option.match(getTrimmedHeader(request.headers, 'webhook-request-callback'), { onNone: () => Effect.void, onSome: (callbackText) => validatePreflightCallback(origin, callbackText, options.allowCallback) });
    const rawRate = getTrimmedHeader(request.headers, 'webhook-request-rate');
    yield* Option.exists(rawRate, (rateText) => !POSITIVE_INT_PATTERN.test(rateText)) ? CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Rate must be a positive integer')() : Effect.void;
    const allowedRateHeader = Option.match(rawRate, {
        onNone: () => (options.allowedRate === undefined ? undefined : `${options.allowedRate}`),
        onSome: (rateText) => {
            const requestedRate = Number.parseInt(rateText, 10);
            return Match.value(options.allowedRate).pipe(
                Match.when('*', () => '*'),
                Match.when(undefined, () => `${requestedRate}`),
                Match.orElse((maxRate) => `${Math.min(requestedRate, maxRate)}`),
            );
        },
    });
    return HttpServerResponse.empty({
        status: HttpStatus.fromLiteral('OK'),
        headers: {
            'webhook-allowed-origin': originValue,
            allow: options.allowMethods ?? 'POST',
            ...(allowedRateHeader === undefined ? {} : { 'webhook-allowed-rate': allowedRateHeader }),
        },
    });
});

const abuseProtection = <ECallback = never, RCallback = never, const Global extends boolean = false>(options: AbuseProtectionOptions<ECallback, RCallback> & { readonly global?: Global | undefined }) =>
    HttpRouter.middleware(
        (httpEffect) =>
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                return yield* request.method === 'OPTIONS' && Headers.has(request.headers, 'webhook-request-origin') ? handlePreflight(request, options) : httpEffect;
            }),
        { global: options.global },
    );

const extractAccessToken = (request: HttpServerRequest.HttpServerRequest): Option.Option<string> =>
    Option.orElse(getTrimmedHeader(request.headers, 'authorization').pipe(Option.flatMap((header) => Option.fromUndefinedOr(BEARER_PATTERN.exec(header)?.groups?.['token']))), () =>
        HttpServerRequest.toURL(request).pipe(
            Option.flatMap((url) => Option.fromNullishOr(url.searchParams.get('access_token'))),
            Option.filter(String.isNonEmpty),
        ),
    );

const preflight = Effect.fnUntraced(function* (
    url: string | URL,
    origin: string,
    options?: {
        readonly requestRate?: number | undefined;
        readonly callbackUrl?: string | URL | undefined;
        readonly bearerToken?: string | Redacted.Redacted | undefined;
        readonly headers?: Headers.Input | undefined;
    },
): Effect.fn.Return<
    {
        readonly allowedOrigin: string;
        readonly allowedRate: Option.Option<number | '*'>;
        readonly allow: Option.Option<string>;
    },
    CloudEventError | HttpClientError.HttpClientError,
    HttpClient.HttpClient
> {
    const trimmedOrigin = String.trim(origin);
    yield* String.isNonEmpty(trimmedOrigin) && !INVALID_ORIGIN_PATTERN.test(trimmedOrigin) ? Effect.void : CloudEventError.abuseProtectionDenied(Option.none(), 'WebHook-Request-Origin must be a non-empty single origin value')();
    const originOption = Option.some(trimmedOrigin);
    yield* options?.requestRate !== undefined && (!Number.isInteger(options.requestRate) || options.requestRate <= 0) ? CloudEventError.abuseProtectionDenied(originOption, 'WebHook-Request-Rate must be a positive integer')() : Effect.void;
    const callbackHref = options?.callbackUrl === undefined ? undefined : (yield* Effect.fromResult(parseCallbackUrl(originOption, options.callbackUrl))).href;
    const request = HttpClientRequest.options(url, {
        headers: Headers.setAll(Headers.fromInput(options?.headers), {
            'webhook-request-origin': trimmedOrigin,
            ...(options?.requestRate === undefined ? {} : { 'webhook-request-rate': `${options.requestRate}` }),
            ...(callbackHref === undefined ? {} : { 'webhook-request-callback': callbackHref }),
        }),
    }).pipe(withBearerToken(options?.bearerToken));
    const response = yield* executeNoRedirects(request);
    const urls = Option.all([HttpClientRequest.toUrl(request), Url.fromString(response.url).pipe(Result.getSuccess)]);
    yield* Option.exists(urls, ([expected, received]) => Url.setHash(expected, '').href !== Url.setHash(received, '').href) ? CloudEventError.abuseProtectionDenied(originOption, 'preflight redirect is not allowed')() : Effect.void;
    const validated = yield* HttpClientResponse.matchStatus(response, {
        0: () => CloudEventError.abuseProtectionDenied(originOption, 'preflight redirect is not allowed')(),
        '3xx': (res) => CloudEventError.abuseProtectionDenied(originOption, `preflight redirect HTTP ${res.status} is not allowed`)(),
        '2xx': (res) => Effect.succeed(res),
        orElse: (res) => CloudEventError.abuseProtectionDenied(originOption, `preflight rejected with HTTP ${res.status}`)(),
    });
    const allowedOrigin = yield* pipe(
        getTrimmedHeader(validated.headers, 'webhook-allowed-origin'),
        Option.filter((value) => value === '*' || value === trimmedOrigin),
        Effect.fromOption(CloudEventError.abuseProtectionDenied(originOption, 'response missing matching WebHook-Allowed-Origin header')),
    );
    const allow = getTrimmedHeader(validated.headers, 'allow');
    yield* Option.exists(allow, (headerValue) => !allowsPost(headerValue)) ? CloudEventError.abuseProtectionDenied(originOption, 'response Allow header does not permit POST')() : Effect.void;
    const allowedRate = yield* getTrimmedHeader(validated.headers, 'webhook-allowed-rate').pipe(
        Option.getOrUndefined,
        Match.value,
        Match.when(undefined, () => Effect.succeedNone),
        Match.when('*', () => Effect.succeedSome('*' as const)),
        Match.when(
            (text) => POSITIVE_INT_PATTERN.test(text),
            (text) => Effect.succeedSome(Number.parseInt(text, 10)),
        ),
        Match.orElse(() => CloudEventError.abuseProtectionDenied(originOption, 'response WebHook-Allowed-Rate must be * or a positive integer')()),
    );
    return {
        allowedOrigin,
        allowedRate,
        allow,
    };
});

const route = <const Defs extends CatalogDefinitions, Handlers extends CatalogHandlers<Defs>>(
    path: HttpRouter.PathInput,
    catalog: EventCatalog<Defs>,
    handlers: Handlers & Record<Exclude<keyof Handlers, Defs[number]['type']>, never>,
    options?: {
        readonly maxBodySize?: ByteSize.Input | undefined;
        readonly acceptBatch?: boolean | undefined;
        readonly parseOptions?: SchemaAST.ParseOptions | undefined;
        readonly uninterruptible?: boolean | undefined;
        readonly redactedParams?: readonly string[] | undefined;
    },
) => {
    const dispatch = catalog.handle<Handlers>(handlers, options?.parseOptions);
    const decodeOptions = options?.maxBodySize === undefined ? undefined : { maxBodySize: options.maxBodySize };
    return HttpRouter.route(
        'POST',
        path,
        Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
            return yield* options?.acceptBatch !== false && ProtocolBinding.detectMode(request.headers, ProtocolBinding.configs.http) === 'batched'
                ? decodeBatch(request, decodeOptions).pipe(Effect.flatMap(Effect.forEach(dispatch)), Effect.as(HttpServerResponse.empty()))
                : decode(request, decodeOptions).pipe(
                      Effect.flatMap(dispatch),
                      Effect.map((result) => (HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty())),
                  );
        }),
        {
            uninterruptible: options?.uninterruptible,
            redactedParams: options?.redactedParams,
        },
    );
};

const connectSseOnce = (url: string | URL, options?: SseClientOptions): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError | Sse.Retry, HttpClient.HttpClient> => {
    const request = HttpClientRequest.get(url, {
        headers: options?.headers,
        accept: 'text/event-stream',
    }).pipe(withBearerToken(options?.bearerToken), (req) => (options?.lastEventId === undefined ? req : HttpClientRequest.setHeader(req, 'last-event-id', options.lastEventId)));
    return request.pipe(HttpClient.execute, Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, (bytes) => sse.decodeBytes(bytes, options?.decodeOptions));
};

const connectSseReconnecting = (url: string | URL, options: SseClientOptions): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError, HttpClient.HttpClient> =>
    Stream.suspend(() => connectSseOnce(url, options).pipe(Stream.catch((error) => (Sse.Retry.is(error) ? error.duration.pipe(Effect.sleep, Stream.fromEffect, Stream.drain, Stream.concat(connectSseReconnecting(url, { ...options, lastEventId: error.lastEventId ?? options.lastEventId }))) : Stream.fail(error)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const sse = {
    encode: <E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Stream.Stream<string, E | CloudEventError, R> =>
        events.pipe(
            Stream.map((event) => EventFormat.json.encodeString(event).pipe(Result.map((data): Sse.Event => ({ _tag: 'Event', id: event.id, event: event.type, data })))),
            Stream.mapEffect(Effect.fromResult),
            Stream.pipeThroughChannel(Sse.encode<E | CloudEventError, unknown>()),
        ),

    decode: <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError | Sse.Retry, R> =>
        chunks.pipe(
            Stream.pipeThroughChannel(Sse.decode<E, unknown>(options)),
            Stream.mapEffect((sseEvent) => Effect.fromResult(EventFormat.json.decode(sseEvent.data))),
        ),

    decodeBytes: <E, R>(chunks: Stream.Stream<Uint8Array, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError | Sse.Retry, R> => sse.decode(Stream.decodeText(chunks), options),

    response: <E = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry>, options?: { readonly status?: number | undefined; readonly headers?: Headers.Input | undefined }): HttpServerResponse.HttpServerResponse => {
        const defaultHeaders = Headers.fromInput({ 'cache-control': 'no-cache, no-transform' });
        return HttpServerResponse.stream(Stream.encodeText(sse.encode(events)), {
            status: options?.status,
            contentType: 'text/event-stream; charset=utf-8',
            headers: options?.headers === undefined ? defaultHeaders : Headers.setAll(defaultHeaders, options.headers),
        });
    },

    client: (url: string | URL, options?: SseClientOptions): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError | Sse.Retry, HttpClient.HttpClient> => (options?.reconnect === true ? connectSseReconnecting(url, options) : connectSseOnce(url, options)),
} as const;

const HttpBinding = {
    encodeRequest,
    encodeBatchRequest,
    encodeResponse,
    encodeBatchResponse,
    decode,
    decodeBatch,
    decodeAny,
    send,
    sendBatch,
    route,
    abuseProtection,
    handlePreflight,
    extractAccessToken,
    preflight,
    sse,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HttpBinding };
