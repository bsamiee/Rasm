import { ByteSize, Effect, Match, Option, pipe, Predicate, Record, type Redacted, Result, type SchemaAST, Stream, String } from 'effect';
import { Sse } from 'effect/encoding';
import { FetchHttpClient, Headers, HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse, HttpIncomingMessage, HttpRouter, HttpServerError, HttpServerRequest, HttpServerResponse, HttpStatus, Url } from 'effect/http';
import { ProtocolBinding } from '#/binding';
import type { EventCatalog } from '#/catalog';
import { CloudEventError } from '#/error';
import type { CloudEvent } from '#/event';
import { EventFormat } from '#/format';

// --- [TYPES] ---------------------------------------------------------------------------

type HttpFormatName = 'json' | 'protobuf';
type CatalogDefinitions = Parameters<typeof EventCatalog.make>[0];
type CatalogHandlers<Defs extends CatalogDefinitions> = Parameters<EventCatalog<Defs>['handle']>[0];
type CatalogHandlerEffect<Handlers, Keys extends PropertyKey> = {
    [K in Keys & keyof Handlers]: Handlers[K] extends (...args: never) => infer Out ? Out : never;
}[Keys & keyof Handlers];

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

// --- [CONSTANTS] -----------------------------------------------------------------------

const FORMATS = {
    json: EventFormat.json,
    protobuf: EventFormat.protobuf,
} as const satisfies Record<HttpFormatName, typeof EventFormat.json | typeof EventFormat.protobuf>;

const SUPPORTED_MEDIA_TYPES = Record.values(FORMATS)
    .map((format) => format.mediaType)
    .join(', ');
const SUPPORTED_BATCH_MEDIA_TYPES = Record.values(FORMATS)
    .map((format) => format.batchMediaType)
    .join(', ');
const UNSIGNED_INT_PATTERN = /^\d+$/u;
const POSITIVE_INT_PATTERN = /^[1-9]\d*$/u;
const INVALID_ORIGIN_PATTERN = /[\s,]/u;
const BEARER_PATTERN = /^bearer[ \t]+(?<token>\S+)$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const getTrimmedHeader = (headers: Headers.Headers, key: string): Option.Option<string> => pipe(Headers.get(headers, key), Option.map(String.trim), Option.filter(String.isNonEmpty));

const withBearerToken =
    (token: string | Redacted.Redacted | undefined) =>
    (request: HttpClientRequest.HttpClientRequest): HttpClientRequest.HttpClientRequest =>
        token === undefined ? request : HttpClientRequest.bearerToken(request, token);

const parseCallbackUrl = (origin: Option.Option<string>, input: string | URL): Result.Result<URL, CloudEventError> => {
    const parsed = Predicate.isString(input) ? Result.mapError(Url.fromString(input), CloudEventError.abuseProtectionDenied(origin, 'invalid WebHook-Request-Callback URL')) : Result.succeed(input);
    return Result.flatMap(parsed, (url) => (url.protocol === 'https:' || url.protocol === 'http:' ? Result.succeed(url) : Result.fail(CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Callback must use http or https scheme')())));
};

const readBoundedBody = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, maxBodySize: ByteSize.Input | undefined): Effect.fn.Return<Uint8Array, E | CloudEventError> {
    if (maxBodySize === undefined) {
        return new Uint8Array(yield* message.arrayBuffer);
    }
    const parsedLimit = ByteSize.fromInput(maxBodySize);
    const limit = Option.flatMap(parsedLimit, ByteSize.toNumber);
    if (Option.isNone(parsedLimit) || Option.isNone(limit)) {
        return yield* CloudEventError.invalidAttribute('maxBodySize', 'must be a non-negative safe integer byte size')();
    }
    const declaredLength = pipe(
        getTrimmedHeader(message.headers, 'content-length'),
        Option.filter((value) => UNSIGNED_INT_PATTERN.test(value)),
        Option.map((value) => Number.parseInt(value, 10)),
    );
    if (Option.isSome(declaredLength) && declaredLength.value > limit.value) {
        return yield* CloudEventError.payloadTooLarge(declaredLength.value, limit.value)();
    }
    const buffer = yield* message.arrayBuffer.pipe(
        Effect.provideService(HttpIncomingMessage.MaxBodySize, parsedLimit.value),
        Effect.mapError((error): E | CloudEventError => (HttpServerError.isHttpServerError(error) && error.reason._tag === 'RequestParseError' && error.reason.reason === 'BodyTooLarge' ? CloudEventError.payloadTooLarge(limit.value + 1, limit.value)(error) : error)),
    );
    const bytes = new Uint8Array(buffer);
    if (bytes.byteLength > limit.value) {
        return yield* CloudEventError.payloadTooLarge(bytes.byteLength, limit.value)();
    }
    return bytes;
});

const decode = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.fn.Return<CloudEvent, E | CloudEventError> {
    const contentType = Headers.get(message.headers, 'content-type');
    const mode = ProtocolBinding.detectMode(message.headers, ProtocolBinding.configs.http);
    if (mode === 'batched') {
        return yield* CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)();
    }
    if (mode === 'unknown') {
        return yield* Option.match(contentType, {
            onSome: () => CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)(),
            onNone: () => CloudEventError.invalidEnvelope('http', 'incoming HTTP message is neither binary nor structured CloudEvent')(),
        });
    }
    if (mode === 'binary') {
        const bytes = yield* readBoundedBody(message, options?.maxBodySize);
        return yield* Effect.fromResult(ProtocolBinding.decodeBinary(ProtocolBinding.configs.http, message.headers, bytes));
    }
    const matched = pipe(
        contentType,
        Option.flatMap(EventFormat.byMediaType),
        Option.filter((entry) => !entry.batched),
    );
    if (Option.isNone(matched)) {
        return yield* CloudEventError.unsupportedMediaType(contentType, SUPPORTED_MEDIA_TYPES)();
    }
    const bytes = yield* readBoundedBody(message, options?.maxBodySize);
    return yield* Effect.fromResult(matched.value.format.decode(bytes));
});

const decodeBatch = Effect.fnUntraced(function* <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.fn.Return<readonly CloudEvent[], E | CloudEventError> {
    const contentType = Headers.get(message.headers, 'content-type');
    const matched = pipe(
        contentType,
        Option.flatMap(EventFormat.byMediaType),
        Option.filter((entry) => entry.batched),
    );
    if (Option.isNone(matched)) {
        return yield* CloudEventError.unsupportedMediaType(contentType, SUPPORTED_BATCH_MEDIA_TYPES)();
    }
    const bytes = yield* readBoundedBody(message, options?.maxBodySize);
    return yield* Effect.fromResult(matched.value.format.decodeBatch(bytes));
});

const decodeAny = <E>(message: HttpIncomingMessage.HttpIncomingMessage<E>, options?: DecodeOptions): Effect.Effect<readonly CloudEvent[], E | CloudEventError> =>
    ProtocolBinding.detectMode(message.headers, ProtocolBinding.configs.http) === 'batched' ? decodeBatch(message, options) : Effect.map(decode(message, options), (event) => [event]);

const encodeRequest = (url: string | URL, event: CloudEvent, options?: EncodeRequestOptions): Result.Result<HttpClientRequest.HttpClientRequest, CloudEventError> => {
    const base = HttpClientRequest.make(options?.method ?? 'POST')(url, { headers: options?.headers }).pipe(withBearerToken(options?.bearerToken));
    if (options?.mode === 'structured') {
        const format = FORMATS[options.format ?? 'json'];
        return Result.map(format.encode(event), (bytes) => HttpClientRequest.bodyUint8Array(base, bytes, format.mediaType));
    }
    return Result.map(ProtocolBinding.encodeBinary(ProtocolBinding.configs.http, event), ({ headers, body }) => {
        const withHeaders = HttpClientRequest.setHeaders(base, headers);
        return Option.match(body, {
            onNone: () => withHeaders,
            onSome: (bytes) => HttpClientRequest.bodyUint8Array(withHeaders, bytes, headers['content-type']),
        });
    });
};

const encodeBatchRequest = (url: string | URL, events: readonly CloudEvent[], options?: Omit<EncodeRequestOptions, 'mode'>): Result.Result<HttpClientRequest.HttpClientRequest, CloudEventError> => {
    const format = FORMATS[options?.format ?? 'json'];
    const base = HttpClientRequest.make(options?.method ?? 'POST')(url, { headers: options?.headers }).pipe(withBearerToken(options?.bearerToken));
    return Result.map(format.encodeBatch(events), (bytes) => HttpClientRequest.bodyUint8Array(base, bytes, format.batchMediaType));
};

const encodeResponse = (event: CloudEvent, options?: EncodeResponseOptions): Result.Result<HttpServerResponse.HttpServerResponse, CloudEventError> => {
    if (options?.mode === 'structured') {
        const format = FORMATS[options.format ?? 'json'];
        return Result.map(format.encode(event), (bytes) =>
            HttpServerResponse.uint8Array(bytes, {
                status: options.status,
                contentType: format.mediaType,
                headers: options.headers,
            }),
        );
    }
    return Result.map(ProtocolBinding.encodeBinary(ProtocolBinding.configs.http, event), ({ headers, body }) => {
        const mergedHeaders = Headers.setAll(Headers.fromInput(options?.headers), headers);
        return Option.match(body, {
            onNone: () => HttpServerResponse.empty({ status: options?.status ?? HttpStatus.fromLiteral('OK'), headers: mergedHeaders }),
            onSome: (bytes) => HttpServerResponse.uint8Array(bytes, { status: options?.status, contentType: headers['content-type'], headers: mergedHeaders }),
        });
    });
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

const send = (url: string | URL, event: CloudEvent, options?: EncodeRequestOptions): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> => Effect.flatMap(Effect.fromResult(encodeRequest(url, event, options)), executeNoRedirects);

const sendBatch = (url: string | URL, events: readonly CloudEvent[], options?: Omit<EncodeRequestOptions, 'mode'>): Effect.Effect<HttpClientResponse.HttpClientResponse, CloudEventError | HttpClientError.HttpClientError, HttpClient.HttpClient> =>
    Effect.flatMap(Effect.fromResult(encodeBatchRequest(url, events, options)), executeNoRedirects);

const handlePreflight = Effect.fnUntraced(function* <ECallback = never, RCallback = never>(request: HttpServerRequest.HttpServerRequest, options: AbuseProtectionOptions<ECallback, RCallback>): Effect.fn.Return<HttpServerResponse.HttpServerResponse, CloudEventError | ECallback, RCallback> {
    const origin = getTrimmedHeader(request.headers, 'webhook-request-origin');
    if (Option.isNone(origin)) {
        return yield* CloudEventError.abuseProtectionDenied(Option.none(), 'missing WebHook-Request-Origin header')();
    }
    if (INVALID_ORIGIN_PATTERN.test(origin.value)) {
        return yield* CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Origin must be a single origin value')();
    }
    const allowed = options.allowedOrigins === '*' || (Predicate.isFunction(options.allowedOrigins) ? options.allowedOrigins(origin.value) : options.allowedOrigins.includes('*') || options.allowedOrigins.includes(origin.value));
    if (!allowed) {
        return yield* CloudEventError.abuseProtectionDenied(origin, 'origin is not allowed')();
    }
    const rawCallback = getTrimmedHeader(request.headers, 'webhook-request-callback');
    if (Option.isSome(rawCallback)) {
        const parsedCallback = yield* Effect.fromResult(parseCallbackUrl(origin, rawCallback.value));
        if (options.allowCallback === false) {
            return yield* CloudEventError.abuseProtectionDenied(origin, 'callback URL handshakes are not permitted')();
        }
        if (Predicate.isFunction(options.allowCallback) && !(yield* options.allowCallback(parsedCallback))) {
            return yield* CloudEventError.abuseProtectionDenied(origin, 'callback URL rejected by policy')();
        }
    }
    const rawRate = getTrimmedHeader(request.headers, 'webhook-request-rate');
    if (Option.isSome(rawRate) && !POSITIVE_INT_PATTERN.test(rawRate.value)) {
        return yield* CloudEventError.abuseProtectionDenied(origin, 'WebHook-Request-Rate must be a positive integer')();
    }
    const allowedRateHeader = Option.match(rawRate, {
        onNone: () => (options.allowedRate === undefined ? undefined : `${options.allowedRate}`),
        onSome: (rateText) => {
            if (options.allowedRate === '*') {
                return '*';
            }
            const requestedRate = Number.parseInt(rateText, 10);
            return options.allowedRate === undefined ? `${requestedRate}` : `${Math.min(requestedRate, options.allowedRate)}`;
        },
    });
    return HttpServerResponse.empty({
        status: HttpStatus.fromLiteral('OK'),
        headers: {
            'webhook-allowed-origin': origin.value,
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
                if (request.method === 'OPTIONS' && Headers.has(request.headers, 'webhook-request-origin')) {
                    return yield* handlePreflight(request, options);
                }
                return yield* httpEffect;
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
    if (!String.isNonEmpty(trimmedOrigin) || INVALID_ORIGIN_PATTERN.test(trimmedOrigin)) {
        return yield* CloudEventError.abuseProtectionDenied(Option.none(), 'WebHook-Request-Origin must be a non-empty single origin value')();
    }
    const originOption = Option.some(trimmedOrigin);
    if (options?.requestRate !== undefined && (!Number.isInteger(options.requestRate) || options.requestRate <= 0)) {
        return yield* CloudEventError.abuseProtectionDenied(originOption, 'WebHook-Request-Rate must be a positive integer')();
    }
    const callbackHref = options?.callbackUrl === undefined ? undefined : (yield* Effect.fromResult(parseCallbackUrl(originOption, options.callbackUrl))).href;
    const request = HttpClientRequest.options(url, {
        headers: Headers.setAll(Headers.fromInput(options?.headers), {
            'webhook-request-origin': trimmedOrigin,
            ...(options?.requestRate === undefined ? {} : { 'webhook-request-rate': `${options.requestRate}` }),
            ...(callbackHref === undefined ? {} : { 'webhook-request-callback': callbackHref }),
        }),
    }).pipe(withBearerToken(options?.bearerToken));
    const response = yield* executeNoRedirects(request);
    const expectedHref = Option.map(HttpClientRequest.toUrl(request), (parsed) => Url.setHash(parsed, '').href);
    const responseHref = String.isNonEmpty(response.url) ? Option.map(Result.getSuccess(Url.fromString(response.url)), (parsed) => Url.setHash(parsed, '').href) : Option.none();
    if (Option.isSome(expectedHref) && Option.isSome(responseHref) && expectedHref.value !== responseHref.value) {
        return yield* CloudEventError.abuseProtectionDenied(originOption, 'preflight redirect is not allowed')();
    }
    const validated = yield* HttpClientResponse.matchStatus(response, {
        0: () => CloudEventError.abuseProtectionDenied(originOption, 'preflight redirect is not allowed')(),
        '3xx': (res) => CloudEventError.abuseProtectionDenied(originOption, `preflight redirect HTTP ${res.status} is not allowed`)(),
        '2xx': (res) => Effect.succeed(res),
        orElse: (res) => CloudEventError.abuseProtectionDenied(originOption, `preflight rejected with HTTP ${res.status}`)(),
    });
    const allowedOrigin = pipe(
        getTrimmedHeader(validated.headers, 'webhook-allowed-origin'),
        Option.filter((value) => value === '*' || value === trimmedOrigin),
    );
    if (Option.isNone(allowedOrigin)) {
        return yield* CloudEventError.abuseProtectionDenied(originOption, 'response missing matching WebHook-Allowed-Origin header')();
    }
    const allow = getTrimmedHeader(validated.headers, 'allow');
    if (Option.isSome(allow)) {
        const methods = allow.value.split(',').map((method) => String.toUpperCase(String.trim(method)));
        if (!methods.includes('POST')) {
            return yield* CloudEventError.abuseProtectionDenied(originOption, 'response Allow header does not permit POST')();
        }
    }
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
        allowedOrigin: allowedOrigin.value,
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
): HttpRouter.Route<HttpServerError.HttpServerError | CloudEventError | Effect.Error<CatalogHandlerEffect<Handlers, Defs[number]['type']>>, Exclude<Effect.Services<CatalogHandlerEffect<Handlers, Defs[number]['type']>>, HttpRouter.Provided>> => {
    const dispatch = catalog.handle(handlers, options?.parseOptions);
    const decodeOptions = options?.maxBodySize === undefined ? undefined : { maxBodySize: options.maxBodySize };
    return HttpRouter.route(
        'POST',
        path,
        Effect.fnUntraced(function* (request: HttpServerRequest.HttpServerRequest) {
            if (options?.acceptBatch !== false && ProtocolBinding.detectMode(request.headers, ProtocolBinding.configs.http) === 'batched') {
                const events = yield* decodeBatch(request, decodeOptions);
                yield* Effect.forEach(events, dispatch);
                return HttpServerResponse.empty();
            }
            const event = yield* decode(request, decodeOptions);
            const result = yield* dispatch(event);
            return HttpServerResponse.isHttpServerResponse(result) ? result : HttpServerResponse.empty();
        }),
        {
            uninterruptible: options?.uninterruptible,
            redactedParams: options?.redactedParams,
        },
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const sse = {
    encode: <E = never, R = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry, R>): Stream.Stream<string, E | CloudEventError, R> =>
        events.pipe(
            Stream.mapEffect((event) =>
                Effect.map(Effect.fromResult(EventFormat.json.encodeString(event)), (data): Sse.Event => ({
                    _tag: 'Event',
                    id: event.id,
                    event: event.type,
                    data,
                })),
            ),
            Stream.pipeThroughChannel(Sse.encode<E | CloudEventError, unknown>()),
        ),

    decode: <E, R>(chunks: Stream.Stream<string, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError | Sse.Retry, R> =>
        chunks.pipe(
            Stream.pipeThroughChannel(Sse.decode<E, unknown>(options)),
            Stream.mapEffect((sseEvent) => Effect.fromResult(EventFormat.json.decode(sseEvent.data))),
        ),

    decodeBytes: <E, R>(chunks: Stream.Stream<Uint8Array, E, R>, options?: Sse.DecodeOptions): Stream.Stream<CloudEvent, E | CloudEventError | Sse.SseError | Sse.Retry, R> => sse.decode(Stream.decodeText(chunks), options),

    response: <E = never>(events: Stream.Stream<CloudEvent, E | Sse.Retry>, options?: { readonly status?: number | undefined; readonly headers?: Headers.Input | undefined }): HttpServerResponse.HttpServerResponse => {
        const defaultHeaders = Headers.fromInput({ 'cache-control': 'no-cache' });
        return HttpServerResponse.stream(Stream.encodeText(sse.encode(events)), {
            status: options?.status,
            contentType: 'text/event-stream; charset=utf-8',
            headers: options?.headers === undefined ? defaultHeaders : Headers.setAll(defaultHeaders, options.headers),
        });
    },

    client: (
        url: string | URL,
        options?: {
            readonly lastEventId?: string | undefined;
            readonly bearerToken?: string | Redacted.Redacted | undefined;
            readonly headers?: Headers.Input | undefined;
            readonly decodeOptions?: Sse.DecodeOptions | undefined;
        },
    ): Stream.Stream<CloudEvent, CloudEventError | HttpClientError.HttpClientError | Sse.SseError | Sse.Retry, HttpClient.HttpClient> => {
        const request = HttpClientRequest.get(url, {
            headers: options?.headers,
            accept: 'text/event-stream',
        }).pipe(withBearerToken(options?.bearerToken), (req) => (options?.lastEventId === undefined ? req : HttpClientRequest.setHeader(req, 'last-event-id', options.lastEventId)));
        return request.pipe(HttpClient.execute, Effect.flatMap(HttpClientResponse.filterStatusOk), HttpClientResponse.stream, (bytes) => sse.decodeBytes(bytes, options?.decodeOptions));
    },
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
