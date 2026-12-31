import { type Data, Duration, Effect, Exit, Match, type Redacted, Schema, Struct } from 'effect';
import { HttpClient, HttpClientError, HttpClientRequest, HttpClientResponse, type UrlParams } from 'effect/http';
import { SchemaRegistryError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Credentials = Data.TaggedEnum<{
    Basic: { readonly username: string; readonly password: Redacted.Redacted };
    Token: { readonly token: Redacted.Redacted };
    OAuth: { readonly issuer: URL; readonly clientId: string; readonly clientSecret: Redacted.Redacted; readonly scope?: string | undefined };
    AzureManagedIdentity: { readonly parameters: UrlParams.Input; readonly issuer?: URL | undefined };
}>;

const AccessToken = Schema.Struct({ access_token: Schema.RedactedFromValue(Schema.String), expires_in: Schema.optionalKey(Schema.Union([Schema.Finite, Schema.FiniteFromString])) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const authorize = Effect.fnUntraced(function* (credentials: Credentials) {
    const current = yield* Effect.cachedWithTTL(Effect.provideContext(grant(credentials), yield* Effect.context<HttpClient.HttpClient>()), Exit.match({ onSuccess: Struct.get('lifetime'), onFailure: () => Duration.zero }));
    return (request: HttpClientRequest.HttpClientRequest) => Effect.map(current, ({ sign }) => sign(request));
});

const grant = Match.typeTags<Credentials>()({
    Basic: ({ username, password }) => Effect.succeed({ sign: HttpClientRequest.basicAuth(username, password), lifetime: Duration.infinity }),
    Token: ({ token }) => Effect.succeed({ sign: HttpClientRequest.bearerToken(token), lifetime: Duration.infinity }),
    OAuth: ({ issuer, clientId, clientSecret, scope }) => issue(HttpClientRequest.post(issuer).pipe(HttpClientRequest.basicAuth(clientId, clientSecret), HttpClientRequest.bodyUrlParams({ grant_type: 'client_credentials', scope }))),
    AzureManagedIdentity: ({ issuer = new URL('http://169.254.169.254/metadata/identity/oauth2/token'), parameters }) => issue(HttpClientRequest.get(issuer, { headers: { metadata: 'true' }, urlParams: parameters })),
});

const issue = (request: HttpClientRequest.HttpClientRequest) =>
    HttpClient.HttpClient.use((client) => HttpClient.withScope(client).execute(request)).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(AccessToken)),
        Effect.scoped,
        Effect.mapBoth({
            onSuccess: ({ access_token, expires_in }) => ({ sign: HttpClientRequest.bearerToken(access_token), lifetime: expires_in === undefined ? Duration.infinity : Duration.seconds(expires_in * 0.8) }),
            onFailure: (error) => (HttpClientError.isHttpClientError(error) && HttpClient.isTransientError(error) ? error : SchemaRegistryError.of({ _tag: HttpClientError.isHttpClientError(error) && error.reason._tag === 'StatusCodeError' ? 'AccessDenied' : 'Configuration' }, request.url, error)),
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { authorize };
