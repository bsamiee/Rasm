# [EFFECT_HTTP]

HTTP client, server, declarative `HttpApi`, OpenAPI generation, and `@rasm/web-hosting` integration over `effect/http` and `effect/http-api` 4.2.1.

## [01]-[HTTP_MODULES]

`effect/http` exports 31 modules covering client transport, server routing, multipart parsing, cookies, caching, and RFC 9457 problem details:

| [INDEX] | [GROUP]  | [MODULES]                                                                                               |
| :-----: | :------- | :------------------------------------------------------------------------------------------------------ |
|  [01]   | Client   | `HttpClient`, `HttpClientRequest`, `HttpClientResponse`, `HttpClientError`, `FetchHttpClient`           |
|  [02]   | Server   | `HttpServer`, `HttpServerRequest`, `HttpServerResponse`, `HttpServerError`, `HttpServerRespondable`     |
|  [03]   | Routing  | `HttpRouter`, `HttpEffect`, `HttpMiddleware`, `HttpPlatform`, `HttpStaticServer`, `FindMyWay`           |
|  [04]   | Messages | `HttpIncomingMessage`, `HttpBody`, `HttpMethod`, `HttpStatus`, `Headers`, `Cookies`, `Url`, `UrlParams` |
|  [05]   | Content  | `Mime`, `Multipart`, `MultipartParser`, `Template`, `Etag`, `ProblemDetails`, `HttpTraceContext`        |

Runtime behavior:
- `FetchHttpClient.layer` runs across Node, browsers, Cloudflare Workers, Bun, and Deno; override `FetchHttpClient.RequestInit` per request
- `Headers.CurrentRedactedNames` redacts sensitive headers (`authorization`, `cookie`, `TelegramChat.secretHeader`) in logs and traces
- `HttpRouter` dispatches routes over `FindMyWay` radix trees and composes `HttpMiddleware` (CORS, logging, tracing via `HttpTraceContext`)
- `ProblemDetails` builds RFC 9457 structured JSON error responses (`application/problem+json`)
- `HttpStaticServer` serves static assets with `Etag` validation and `Mime` content-type detection

## [02]-[HTTP_API]

`effect/http-api` exports 14 modules for schema-driven REST contracts, OpenAPI emission, and typed clients:

| [INDEX] | [MODULE]             | [ROLE]                                                                                             |
| :-----: | :------------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | `HttpApi`            | Top-level API definition aggregating `HttpApiGroup` values                                         |
|  [02]   | `HttpApiGroup`       | Named endpoint group with shared prefix, middleware, and error schemas                             |
|  [03]   | `HttpApiEndpoint`    | Typed route declaration (method, path params, query, headers, payload, success, error)             |
|  [04]   | `HttpApiSchema`      | Content-type encodings, status annotations, multipart, and raw stream schemas                      |
|  [05]   | `HttpApiError`       | Standard HTTP status errors (`BadRequest`, `Unauthorized`, `Forbidden`, `NotFound`)                |
|  [06]   | `HttpApiSecurity`    | Bearer, API key, Basic, and OpenID Connect security schemes                                        |
|  [07]   | `HttpApiMiddleware`  | Typed request authentication and context injection middleware                                      |
|  [08]   | `HttpApiBuilder`     | Implements groups and mounts `HttpApi` onto `HttpRouter` (`layer`, `group`, `handler`, `endpoint`) |
|  [09]   | `HttpApiClient`      | Derives typed client methods over `HttpClient` from an `HttpApi` definition                        |
|  [10]   | `HttpApiClientError` | Client decode and transport error wrappers                                                         |
|  [11]   | `HttpApiTest`        | In-memory test client executing handlers without opening a network socket                          |
|  [12]   | `OpenApi`            | Generates OpenAPI 3.1 specifications directly from `HttpApi`                                       |
|  [13]   | `HttpApiSwagger`     | Serves interactive Swagger UI bound to generated `OpenApi` JSON                                    |
|  [14]   | `HttpApiScalar`      | Serves Scalar API reference bound to generated `OpenApi` JSON                                      |

`@effect/openapi-generator@4.2.1` provides CLI binary `openapigen` to generate Effect Schema types, `HttpClient` wrappers, and `HttpApi` modules from OpenAPI specs.

## [03]-[RASM_WEB_HOSTING]

`@rasm/web-hosting` integrates `effect/http`, `effect/http-api`, and `effect/ui/html` across Node and Cloudflare Workers:

| [INDEX] | [SUBPATH]             | [ROLE]                                                                                                          |
| :-----: | :-------------------- | :-------------------------------------------------------------------------------------------------------------- |
|  [01]   | `./server`            | Conditional export: `./cloudflare/serve.ts` on `workerd`, `./node/serve.ts` on Node                             |
|  [02]   | `./mount`             | `Mount.make` composes app routes, probes, and `ResponsePolicy` middleware; `Mount.untraced` skips route tracing |
|  [03]   | `./html/renderer`     | `Renderer` over `HtmlServer.renderToHtml` + `HtmlServer.document` with nonce replacement                        |
|  [04]   | `./html/hydrate`      | `hydrate` reads the `#state` script and props, then runs `HtmlHydrate.hydrateEffect`                            |
|  [05]   | `./auth/identity`     | `Identity.provide` composes identity, session middleware, and sign-in routes for declared access                |
|  [06]   | `./auth/current-user` | `CurrentUser` service, its `User` schema, and the `RequireSignedIn`/`RequireAllowed` middleware                 |
|  [07]   | `./auth/session`      | Visitor-safe `Session.State`, `ReturnTo`, `paths`, and `signIn` link, importing `effect` `Schema` alone         |
|  [08]   | `./cloudflare/worker` | `Worker.make` Worker handler over one isolate `Layer` graph; `Worker` is the invocation's `ExecutionContext`    |
|  [09]   | `./cloudflare/kv`     | `WorkersKv.layer` provides `KeyValueStore` over a Workers KV namespace                                          |
|  [10]   | `./vite/node`         | Vite Node server build plugin adding `'production'` resolve condition                                           |
|  [11]   | `./vite/site-assets`  | Generates light/dark favicons and `theme-color` meta tags from the roles of a site's `ColorScheme`              |

Server entry contract:
- Both `node/serve.ts` and `cloudflare/serve.ts` statically import `Renderer` from `#/html/renderer`
- `serve(...)` mounts every server through `Mount.make` and provides `Renderer.fromFileSystem` or `Renderer.fromFetcher`
- `Mount.make` answers a route failing with `HostingError` by the Problem response its reason maps to, reporting the error at its severity
