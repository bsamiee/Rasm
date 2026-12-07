import { Effect, Layer, Option } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError, type HttpClientRequest } from 'effect/http';
import { ChatRuntimeError } from '#/error';

// --- [OPERATIONS] ----------------------------------------------------------------------

const violationError = (request: HttpClientRequest.HttpClientRequest, url: string, detail: string, subject: string) =>
    new HttpClientError.HttpClientError({
        reason: new HttpClientError.TransportError({
            request,
            cause: ChatRuntimeError.of({ _tag: 'RedirectPolicyViolation', url, detail }, subject)(),
            description: `${subject}: ${detail}`,
        }),
    });

const noRedirect = (client: HttpClient.HttpClient, subject: string): HttpClient.HttpClient =>
    HttpClient.transform(client, (responseEffect, request) =>
        Effect.gen(function* () {
            const currentInit = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
            const forbiddenRedirect = currentInit.pipe(
                Option.flatMap(({ redirect }) => Option.fromUndefinedOr(redirect)),
                Option.filter((redirect) => redirect !== 'manual'),
            );
            yield* Option.match(forbiddenRedirect, { onNone: () => Effect.void, onSome: (redirect) => violationError(request, request.url, `redirect mode "${redirect}" is forbidden; must be "manual"`, subject) });
            const nextInit: globalThis.RequestInit = { ...Option.getOrUndefined(currentInit), redirect: 'manual' };
            const response = yield* Effect.provideService(responseEffect, FetchHttpClient.RequestInit, nextInit);
            const parsed = URL.parse(request.url);
            const expected = parsed === null ? undefined : `${parsed.origin}${parsed.pathname}${parsed.search}`;
            return yield* expected !== undefined && response.url !== '' && response.url !== expected ? violationError(request, response.url, `response redirected from ${expected}`, subject) : Effect.succeed(response);
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const ChatHttp = {
    noRedirect,
    layerNoRedirect: (subject: string): Layer.Layer<HttpClient.HttpClient> =>
        HttpClient.HttpClient.pipe(
            Effect.map((client) => noRedirect(client, subject)),
            Layer.effect(HttpClient.HttpClient),
            Layer.provide(FetchHttpClient.layer),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatHttp };
