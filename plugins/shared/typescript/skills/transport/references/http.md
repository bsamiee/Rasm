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

- Apply decorators in strict order: `withBaggage` -> `timeout` -> `withRateLimiter` -> `retryTransient` -> `withCircuitBreaker`
- Pass explicit `times` on `HttpClient.withRateLimiter`; omitting `times` retries `429` indefinitely and stalls HalfOpen circuit probes
- Place `HttpClient.timeout` before `retryTransient` for a per-attempt timeout, or after `retryTransient` for a total request deadline
- Place `withCircuitBreaker` after `retryTransient`; open circuits fail fast, `retryTransient` skips `CircuitBreakerError`, recording one outcome
- `withCircuitBreaker` inspects status and headers only without consuming the response body stream; body read failures occur afterward
- `HttpClient.followRedirects` strips `authorization`, `proxy-authorization`, `cookie`, and `baggage` on cross-origin hops
- `FetchHttpClient` auto-follows redirects, leaking `baggage` cross-origin unless `RequestInit` sets `{ redirect: 'manual' }` with `followRedirects`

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

| [INDEX] | [MIDDLEWARE]                                | [BEHAVIOR]                                                           |
| :-----: | :------------------------------------------ | :------------------------------------------------------------------- |
|  [01]   | `HttpMiddleware.xForwardedHeaders`          | Trusts `X-Forwarded-*` strictly from `IpNetwork` `trustedProxies`    |
|  [02]   | `HttpMiddleware.tracer` / `baggage`         | Propagates W3C trace context and `HttpTraceContext.CurrentBaggage`   |
|  [03]   | `HttpMiddleware.layerTracerDisabledForUrls` | Skips tracing for health paths; pair with `TracerHeaderFilter`       |
|  [04]   | `HttpMiddleware.logger`                     | Structured access logs; suppress per route via `withLoggerDisabled`  |
|  [05]   | `HttpMiddleware.rateLimit`                  | Enforces server-side `RateLimiter` budgets before route execution    |
|  [06]   | `HttpMiddleware.cors`                       | Handles CORS preflight and allowlist response headers                |
|  [07]   | `HttpMiddleware.decompression`              | Inflates `gzip` and RFC 1950 `deflate` only; rejects `br`/`zstd` 415 |
|  [08]   | `HttpMiddleware.compression`                | Negotiates `zstd` (opt-in), `br`, `gzip`; skips `no-transform`       |
|  [09]   | `HttpMiddleware.searchParamsParser`         | Parses query parameters into `HttpServerRequest.ParsedSearchParams`  |

- `HttpMiddleware.compression` compresses `text/*` by default; set `Cache-Control: no-transform` or `Content-Encoding: identity` on SSE responses
- Use `HttpServerRequest.upgradeWith({ headers })` for custom `101` headers on non-WebSocket upgrades (WebSocket upgrades reject custom headers)
- Customize trace span names via `HttpMiddleware.SpanNameGenerator` and redact sensitive headers via `Headers.CurrentRedactedNames`
- Serve static assets with `HttpStaticServer.layer` or `HttpStaticServer.make` for `Etag`, `304`, byte-range streaming, and SPA fallback
- Manage cookies via `Cookies`, RFC 9457 responses via `ProblemDetails`, and Fetch/Workers hosting via `HttpRouter.toWebHandler`
