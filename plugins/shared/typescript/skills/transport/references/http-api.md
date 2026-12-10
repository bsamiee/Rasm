# [TRANSPORT_HTTP_API]

One `HttpApi` value is the contract its server, client, and OpenAPI document derive from.

## [01]-[MODULES]

`effect/http-api` splits contract, implementation, and documentation:

| [INDEX] | [MODULE]                                     | [ROLE]                                                                        |
| :-----: | :------------------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `HttpApi`, `HttpApiGroup`, `HttpApiEndpoint` | Composable API root, endpoint groups, path/query/header/body/response specs   |
|  [02]   | `HttpApiSchema`                              | Status annotations, headers, streams, SSE, NDJSON, multipart, upgrade codecs  |
|  [03]   | `HttpApiError`, `HttpApiClientError`         | Standard HTTP error schemas and `HttpApiClientError.wrap` client error mapper |
|  [04]   | `HttpApiSecurity`, `HttpApiMiddleware`       | Bearer/basic/API-key security schemes, server and client middleware layers    |
|  [05]   | `HttpApiBuilder`, `HttpApiClient`            | Router handler layers (`group`, `handle`, `layer`) and typed `make` clients   |
|  [06]   | `OpenApi`, `HttpApiScalar`, `HttpApiSwagger` | OpenAPI document generation with Scalar and Swagger UI router layers          |

## [02]-[DECLARATION_AND_PARSE_OPTIONS]

Endpoints state every part of a request and response as a schema:

```ts
import { Schema } from 'effect';
import { HttpApi, HttpApiEndpoint, HttpApiGroup, HttpApiSchema } from 'effect/http-api';

const Article = Schema.Struct({ id: Schema.String, title: Schema.NonEmptyString });

class ArticleNotFound extends Schema.TaggedError<ArticleNotFound>()('ArticleNotFound', { id: Schema.String }) {}

const ArticlesApi = HttpApiGroup.make('articles').add(
    HttpApiEndpoint.get('find', '/articles/:id', {
        params: { id: Schema.String },
        success: HttpApiSchema.WithHeaders(Article, { etag: Schema.String }),
        error: ArticleNotFound.pipe(HttpApiSchema.status('NotFound')),
    }),
);

const CatalogApi = HttpApi.make('catalog')
    .add(ArticlesApi)
    .annotate(HttpApi.ParseOptions, { onExcessProperty: 'error' })
    .annotate(HttpApi.HeadersParseOptions, {});
```

- `HeadersParseOptions` accepts transport and proxy headers no endpoint declares, which strict `ParseOptions` refuses
- Parse options replace each other from API to group to endpoint, and an option of one part (`QueryParseOptions`) wins over `ParseOptions`
- Bodies take an encoding (`asJson`, `asFormUrlEncoded`, `asMultipart`, `asMultipartStream`, `asText`), and empty answers `asNoContent`
- Streams take `StreamUint8Array`, `StreamNdjson`, or `StreamSse`, where `keepAlive` sends heartbeats through idle proxies
- `Upgrade` types a protocol switch, and `HttpApiClient` returns its raw connection
- `HttpApi.RedactedNames` hides parameters and headers from traces, and `HttpApi.AdditionalSchemas` adds components to the document

## [03]-[SECURITY_MIDDLEWARE_AND_ERRORS]

Middleware declares what it provides and how it fails, and the client side attaches the credential:

```ts
import { Context, Effect, Layer, Redacted, Schema } from 'effect';
import { HttpApiMiddleware, HttpApiSchema, HttpApiSecurity } from 'effect/http-api';

class Caller extends Context.Service<Caller, { readonly subject: string }>()('@app/Caller') {}

class Unauthorized extends Schema.TaggedError<Unauthorized>()('Unauthorized', {}) {}

class Authorization extends HttpApiMiddleware.Service<Authorization, { provides: Caller }>()('@app/Authorization', {
    error: Unauthorized.pipe(HttpApiSchema.status('Unauthorized')),
    requiredForClient: true,
    security: { bearer: HttpApiSecurity.bearer },
}) {
    static readonly layer = (verify: (token: Redacted.Redacted) => Effect.Effect<Caller['Service'], Unauthorized>) =>
        Layer.succeed(this, {
            bearer: (handled, { credential }) => Effect.provideServiceEffect(handled, Caller, verify(credential)),
        });
    static readonly client = (token: Effect.Effect<Redacted.Redacted>) => HttpApiMiddleware.layerClientSecurity(this, 'bearer', token);
}
```

`verify` checks a token and returns its subject:
- `.middleware(Authorization)` on an API, group, or endpoint protects what it holds
- `HttpApiMiddleware.ProblemDetails` with `layerProblemDetails()` answers decode failures as RFC 9457 problems, and `asProblem` a declared error
- `layerSchemaErrorTransform` maps decode failures onto a declared error
- `HttpApiClientError.wrap` folds transport and decode failures of a client call into one error beside the declared ones

## [04]-[OPENAPI_AND_SERVING]

Handlers group by name, and one API value builds the routes, the document, and the client:

```ts
import { Context, Effect, HashMap, Layer } from 'effect';
import { HttpApiBuilder, HttpApiClient, HttpApiScalar, HttpApiSchema } from 'effect/http-api';

const held = HashMap.make(['a', Article.make({ id: 'a', title: 'A' })]);

const ArticlesLive = HttpApiBuilder.group(CatalogApi, 'articles', (handlers) =>
    handlers.handle('find', ({ params: { id } }) =>
        Effect.mapBoth(Effect.fromOption(HashMap.get(held, id)), {
            onFailure: () => new ArticleNotFound({ id }),
            onSuccess: (body) => HttpApiSchema.withHeaders({ body, headers: { etag: '"1"' } }),
        }),
    ),
);

const CatalogRoutes = Layer.mergeAll(Layer.provide(HttpApiBuilder.layer(CatalogApi), ArticlesLive), HttpApiScalar.layer(CatalogApi));

class Catalog extends Context.Service<Catalog>()('@app/Catalog', {
    make: HttpApiClient.make(CatalogApi, { baseUrl: 'https://catalog.example' }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}
```

- `HttpRouter.serve(CatalogRoutes)` hosts the routes, and `HttpRouter.toWebHandler` turns them into a `fetch` handler
- `OpenApi.fromApi(CatalogApi)` returns the document for a generator or a committed file
- `HttpApiClient.urlBuilder(CatalogApi)` writes links from the same paths
