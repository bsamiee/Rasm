import { Cache, type Data, Duration, Effect, Exit, Match, type Redacted, Schema, Struct, UndefinedOr } from 'effect';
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
    const grants = yield* Cache.makeWith(grant, { capacity: 1, timeToLive: Exit.match({ onSuccess: Struct.get('lifetime'), onFailure: () => Duration.zero }), requireServicesAt: 'construction' });
    return (request: HttpClientRequest.HttpClientRequest) =>
        grants.pipe(
            Cache.get(credentials),
            Effect.map(({ sign }) => sign(request)),
        );
});

const issue = (request: HttpClientRequest.HttpClientRequest) =>
    HttpClient.execute(request).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(AccessToken)),
        Effect.mapBoth({
            onSuccess: ({ access_token, expires_in }) => ({ sign: HttpClientRequest.bearerToken(access_token), lifetime: UndefinedOr.match(expires_in, { onUndefined: () => Duration.infinity, onDefined: (seconds) => Duration.seconds(seconds * 0.8) }) }),
            onFailure: (error) => (HttpClientError.isHttpClientError(error) && HttpClient.isTransientError(error) ? error : SchemaRegistryError.of({ _tag: HttpClientError.isHttpClientError(error) && error.reason._tag === 'StatusCodeError' ? 'AccessDenied' : 'Configuration' }, request.url, error)),
        }),
    );

const grant = Match.typeTags<Credentials>()({
    Basic: ({ username, password }) => Effect.succeed({ sign: HttpClientRequest.basicAuth(username, password), lifetime: Duration.infinity }),
    Token: ({ token }) => Effect.succeed({ sign: HttpClientRequest.bearerToken(token), lifetime: Duration.infinity }),
    OAuth: ({ issuer, clientId, clientSecret, scope }) => issue(HttpClientRequest.post(issuer).pipe(HttpClientRequest.basicAuth(clientId, clientSecret), HttpClientRequest.bodyUrlParams({ grant_type: 'client_credentials', scope }))),
    AzureManagedIdentity: ({ issuer = new URL('http://169.254.169.254/metadata/identity/oauth2/token'), parameters }) => issue(HttpClientRequest.get(issuer, { headers: { metadata: 'true' }, urlParams: parameters })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { authorize };
