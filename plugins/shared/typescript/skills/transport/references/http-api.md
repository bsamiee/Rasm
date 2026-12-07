# [TRANSPORT_HTTP_API]

Schema-driven HTTP contracts, parse options, security middleware, RFC 9457 errors, typed clients, and OpenAPI generation in `effect/http-api`.

## [01]-[MODULES]

| [INDEX] | [MODULE]                                     | [ROLE]                                                                        |
| :-----: | :------------------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `HttpApi`, `HttpApiGroup`, `HttpApiEndpoint` | Composable API root, endpoint groups, path/query/header/body/response specs   |
|  [02]   | `HttpApiSchema`                              | Status annotations, headers, streams, SSE, NDJSON, multipart, upgrade codecs  |
|  [03]   | `HttpApiError`, `HttpApiClientError`         | Standard HTTP error schemas and `HttpApiClientError.wrap` client error mapper |
|  [04]   | `HttpApiSecurity`, `HttpApiMiddleware`       | Bearer/basic/API-key security schemes, server and client middleware layers    |
|  [05]   | `HttpApiBuilder`, `HttpApiClient`            | Router handler layers (`group`, `handle`, `layer`) and typed `make` clients   |
|  [06]   | `OpenApi`, `HttpApiScalar`, `HttpApiSwagger` | OpenAPI document generation with Scalar and Swagger UI router layers          |
|  [07]   | `HttpApiTest`                                | In-memory router-backed test client layers                                    |

## [02]-[DECLARATION_AND_PARSE_OPTIONS]

- Compose endpoints via `HttpApiEndpoint` (`get`, `post`, `put`, `patch`, `delete`, `query`, `head`, `options`) and `HttpApiSchema.status`
- Use `HttpApiSchema` framing helpers: `WithHeaders`, `withHeaders`, `encodeToWithHeaders`, `StreamUint8Array`, `StreamNdjson`, `StreamSse`, `Upgrade`
- Pass `{ keepAlive }` on `HttpApiSchema.StreamSse` for SSE heartbeats
- `Sse.decode` emits `Sse.Retry` as a channel failure; `Sse.encode` serializes upstream `Sse.Retry` failures as `retry:` directives
- Use `HttpApiSchema` codecs: `asMultipart`, `asMultipartStream`, `asJson`, `asFormUrlEncoded`, `asText`, `asUint8Array`, `asNoContent`, `asProblem`
- Tune decoding through `HttpApi.ParseOptions` and per-part keys (`Params`, `Query`, `Headers`, `Payload`, `Success`, `Error` `*ParseOptions`)
- Configure redaction and extra OpenAPI components via `HttpApi.RedactedNames` and `HttpApi.AdditionalSchemas`
- Pair `{ onExcessProperty: 'error' }` on `HttpApi.ParseOptions` with `.annotate(HttpApi.HeadersParseOptions, {})` to accept extra proxy headers

```ts
import { Schema } from 'effect';
import { HttpApi, HttpApiEndpoint, HttpApiGroup, HttpApiSchema } from 'effect/http-api';

class Document extends Schema.Class<Document, { readonly brand: unique symbol }>('Document')({
    id: Schema.String,
    title: Schema.String,
}) {}

class DocumentNotFound extends Schema.TaggedError<DocumentNotFound, { readonly brand: unique symbol }>('DocumentNotFound')(
    'DocumentNotFound',
    { id: Schema.String },
) {}

const DocumentsGroup = HttpApiGroup.make('documents').add(
    HttpApiEndpoint.get('find', '/documents/:id', {
        params: { id: Schema.String },
        success: HttpApiSchema.WithHeaders(Document, { etag: Schema.String }),
        error: DocumentNotFound.pipe(HttpApiSchema.status('NotFound')),
    }),
);

const CatalogApi = HttpApi.make('catalog')
    .add(DocumentsGroup)
    .annotate(HttpApi.ParseOptions, { onExcessProperty: 'error' })
    .annotate(HttpApi.HeadersParseOptions, {});

export { CatalogApi };
```

## [03]-[SECURITY_MIDDLEWARE_AND_ERRORS]

- Declare authentication with `HttpApiSecurity.bearer`, `basic`, `http`, or `apiKey` inside `HttpApiMiddleware.Service`
- Attach client credentials through `HttpApiMiddleware.layerClientSecurity(AuthMiddleware, 'bearer', tokenEffect)` or `HttpApiMiddleware.layerClient`
- Emit RFC 9457 `application/problem+json` responses with `HttpApiMiddleware.ProblemDetails` and `HttpApiMiddleware.layerProblemDetails()`
- Map custom error schemas with `HttpApiSchema.asProblem` or transform decode failures via `HttpApiMiddleware.layerSchemaErrorTransform`
- Map `HttpApiClient.make`, `group`, or `endpoint` failures through `HttpApiClientError.wrap` rather than switching on raw status codes

## [04]-[OPENAPI_AND_SERVING]

- Implement handlers with `HttpApiBuilder.group(api, 'documents', (h) => h.handle('find', ...))`, combine via `HttpApiBuilder.layer(api)`
- Derive OpenAPI documents via `OpenApi.fromApi(api)` and mount docs with `HttpApiScalar.layer` or `HttpApiSwagger.layer`
