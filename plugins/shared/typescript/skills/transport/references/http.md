# [TRANSPORT_HTTP]

Requests and responses without a declared contract: proxies, webhooks, files, and calls to outside services.

## [01]-[MODULES]

`effect/http` groups its modules by side:

| [INDEX] | [GROUP]      | [MODULES]                                                                                          |
| :-----: | :----------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | Client       | `HttpClient`, `HttpClientRequest`, `HttpClientResponse`, `HttpClientError`, `FetchHttpClient`      |
|  [02]   | Server       | `HttpServer`, `HttpServerRequest`, `HttpServerResponse`, `HttpServerRespondable`                   |
|  [03]   | Server core  | `HttpServerError`, `HttpEffect`, `HttpPlatform`                                                    |
|  [04]   | Routing      | `HttpRouter`, `FindMyWay`, `HttpMiddleware`, `HttpStaticServer`                                    |
|  [05]   | Message      | `HttpIncomingMessage`, `HttpBody`, `HttpMethod`, `HttpStatus`, `Headers`, `Cookies`                |
|  [06]   | Wire helpers | `ProblemDetails`, `Url`, `UrlParams`, `Template`, `Mime`, `Etag`, `Multipart*`, `HttpTraceContext` |

## [02]-[CLIENT_RESILIENCE]

Decorators wrap a client inside out, so their order decides what each one counts:

```ts
import { Context, Effect, flow, Layer, Schedule, Schema } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { CircuitBreaker } from 'effect/persistence';

const Rate = Schema.Struct({ currency: Schema.String, value: Schema.Finite });

class Rates extends Context.Service<Rates>()('@app/Rates', {
    make: Effect.gen(function* () {
        const breaker = yield* CircuitBreaker.make({ tripPolicy: CircuitBreaker.consecutive(5), openDuration: '30 seconds' });
        const client = (yield* HttpClient.HttpClient).pipe(
            HttpClient.mapRequest(HttpClientRequest.prependUrl('https://rates.example')),
            HttpClient.filterStatusOk,
            HttpClient.timeout('5 seconds'),
            HttpClient.retryTransient({ times: 3, schedule: Schedule.jittered(Schedule.exponential('200 millis')) }),
            HttpClient.withCircuitBreaker({ breaker }),
        );
        return {
            find: flow(
                (currency: string) => client.get('/rates', { urlParams: { currency } }),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Rate)),
            ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}
```

- `timeout` inside `retryTransient` bounds one attempt, outside it the whole loop, and body reads need a deadline of their own
- `withRateLimiter` sits inside `retryTransient` with `times` set, as a `429` otherwise retries without end
- `withCircuitBreaker` outside `retryTransient` records one outcome per call, and an open circuit skips the loop
- `Retry-After` sets the shortest wait of a retry, and `Schedule.while(HttpClient.retryAfterAtMost(max))` refuses a longer one
- `HttpClient.withBaggage` sends trace baggage to a service inside one trust boundary
- `followRedirects` drops credentials and baggage on another origin, over `fetch` with `FetchHttpClient.RequestInit` set to `{ redirect: 'manual' }`

## [03]-[SERVER_MIDDLEWARE_AND_STATIC]

`HttpRouter.middleware` applies each to its routes, and `HttpRouter.serve` to every route:

| [INDEX] | [MIDDLEWARE]                        | [BEHAVIOR]                                                     |
| :-----: | :---------------------------------- | :------------------------------------------------------------- |
|  [01]   | `HttpMiddleware.xForwardedHeaders`  | Client address from `X-Forwarded-*` of `trustedProxies`        |
|  [02]   | `HttpMiddleware.baggage`            | Incoming baggage as `HttpTraceContext.CurrentBaggage`          |
|  [03]   | `HttpMiddleware.TracerDisabledWhen` | No spans for requests its predicate matches                    |
|  [04]   | `HttpMiddleware.withLoggerDisabled` | No access log for one route                                    |
|  [05]   | `HttpMiddleware.rateLimit`          | `429` with quota headers, one store `key` per rule and caller  |
|  [06]   | `HttpMiddleware.cors`               | Preflight answers and allowlist headers                        |
|  [07]   | `HttpMiddleware.decompression`      | `gzip` and `deflate` up to `maxDecompressedSize`, others `415` |
|  [08]   | `HttpMiddleware.compression`        | Negotiated encoding, `zstd` once `algorithms` lists it         |
|  [09]   | `HttpMiddleware.searchParamsParser` | Query parameters as `HttpServerRequest.ParsedSearchParams`     |

- `layerTracerDisabledForUrls` compares whole URLs, so a query string brings the span of a health path back, and a predicate over the path covers it
- Compression on Node flushes each chunk of a stream, and hosts with `CompressionStream` can hold chunks back
- Event streams and responses mixing secrets with caller input set `Cache-Control: no-transform`, which compression skips
- `Headers.CurrentRedactedNames` hides header values in spans
- `HttpStaticServer.layer` serves a folder with `Etag`, `304`, byte ranges, and a single-page fallback
- `request.upgradeWith({ headers })` adds headers to the `101` of a protocol other than WebSocket
- `HttpRouter.toWebHandler` hosts a router on any runtime with a `fetch` entry
