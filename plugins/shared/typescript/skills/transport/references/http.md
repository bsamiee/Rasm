# [TRANSPORT_HTTP]

Low-level HTTP clients, resilience pipelines, routers, server middleware, static asset serving, headers, and cookies in `effect/http`.

## [01]-[MODULES]

| [INDEX] | [GROUP]      | [MODULES]                                                                                          |
| :-----: | :----------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | Client       | `HttpClient`, `HttpClientRequest`, `HttpClientResponse`, `HttpClientError`, `FetchHttpClient`      |
|  [02]   | Server       | `HttpServer`, `HttpServerRequest`, `HttpServerResponse`, `HttpServerRespondable`                   |
|  [03]   | Server core  | `HttpServerError`, `HttpEffect`, `HttpPlatform`                                                    |
|  [04]   | Routing      | `HttpRouter`, `FindMyWay`, `HttpMiddleware`, `HttpStaticServer`                                    |
|  [05]   | Message      | `HttpIncomingMessage`, `HttpBody`, `HttpMethod`, `HttpStatus`, `Headers`, `Cookies`                |
|  [06]   | Wire helpers | `ProblemDetails`, `Url`, `UrlParams`, `Template`, `Mime`, `Etag`, `Multipart*`, `HttpTraceContext` |

## [02]-[CLIENT_RESILIENCE]

- Apply client decorators in strict order: `withBaggage` -> `timeout` -> `retryTransient` / `withRateLimiter` -> `withCircuitBreaker`
- Place `HttpClient.timeout` before `retryTransient` for a per-attempt timeout, or after `retryTransient` for a total request deadline
- Place `HttpClient.withCircuitBreaker` after `retryTransient` and `withRateLimiter`; open circuits fail fast without entering retry loops
- `retryTransient` never retries `CircuitBreakerError`, and `withCircuitBreaker` records one outcome per logical call
- `withCircuitBreaker` inspects status and headers only without consuming the response body stream; body read failures occur afterward
- `HttpClient.followRedirects` strips `authorization`, `proxy-authorization`, `cookie`, and `baggage` automatically on cross-origin hops
- Provide `FetchHttpClient.layer` on browsers and Cloudflare Workers; provide `NodeHttpClient.layerUndici` on Node

```ts
import { Effect, Schedule } from 'effect';
import { HttpClient } from 'effect/http';
import { CircuitBreaker } from 'effect/persistence';

const makeResilientClient = Effect.fnUntraced(function* () {
    const base = yield* HttpClient.HttpClient;
    const breaker = yield* CircuitBreaker.make({
        tripPolicy: CircuitBreaker.consecutive(5),
        openDuration: '30 seconds',
    });
    return base.pipe(
        HttpClient.filterStatusOk,
        HttpClient.withBaggage,
        HttpClient.timeout('5 seconds'),
        HttpClient.retryTransient({
            times: 3,
            schedule: Schedule.exponential('200 millis'),
        }),
        HttpClient.withCircuitBreaker({ breaker }),
    );
});

export { makeResilientClient };
```

## [03]-[SERVER_MIDDLEWARE_AND_STATIC]

| [INDEX] | [MIDDLEWARE]                                | [BEHAVIOR]                                                          |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------ |
|  [01]   | `HttpMiddleware.xForwardedHeaders`          | Trusts `X-Forwarded-*` strictly from `IpNetwork` `trustedProxies`   |
|  [02]   | `HttpMiddleware.tracer` / `baggage`         | Propagates W3C trace context and `HttpTraceContext.CurrentBaggage`  |
|  [03]   | `HttpMiddleware.layerTracerDisabledForUrls` | Skips tracing for health paths; pair with `TracerHeaderFilter`      |
|  [04]   | `HttpMiddleware.logger`                     | Structured access logs; suppress per route via `withLoggerDisabled` |
|  [05]   | `HttpMiddleware.rateLimit`                  | Enforces server-side `RateLimiter` budgets before route execution   |
|  [06]   | `HttpMiddleware.cors`                       | Handles CORS preflight and allowlist response headers               |
|  [07]   | `HttpMiddleware.decompression`              | Inflates request bodies bounded by `maxDecompressedSize`            |
|  [08]   | `HttpMiddleware.compression`                | Negotiates `zstd` (opt-in), `br`, `gzip`; skips `no-transform`      |
|  [09]   | `HttpMiddleware.searchParamsParser`         | Parses query parameters into `HttpServerRequest.ParsedSearchParams` |

- Customize trace span names via `HttpMiddleware.SpanNameGenerator` and redact sensitive headers via `Headers.CurrentRedactedNames`
- Serve static assets with `HttpStaticServer.layer` or `HttpStaticServer.make` for `Etag`, `304`, byte-range streaming, and SPA fallback
- Manage HTTP cookies through `Cookies` and standalone RFC 9457 error responses through `ProblemDetails.Schema` and `ProblemDetails.toResponse`
- Expose any `HttpRouter` layer on Fetch hosts or Cloudflare Workers via `HttpRouter.toWebHandler(RouterLayer)`
