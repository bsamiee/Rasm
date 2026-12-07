import { Effect, Layer, Option } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError, type HttpClientRequest } from 'effect/http';
import { ChatRuntimeError } from '#/error';

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalUrl = (request: HttpClientRequest.HttpClientRequest): Option.Option<string> => {
    const parsed = URL.parse(request.url);
    if (parsed === null) {
        return Option.none();
    }
    parsed.hash = '';
    return Option.some(parsed.href);
};

const violationError = (request: HttpClientRequest.HttpClientRequest, url: string, detail: string, subject: string) =>
    new HttpClientError.HttpClientError({
        reason: new HttpClientError.TransportError({
            request,
            cause: ChatRuntimeError.of({ _tag: 'RedirectPolicyViolation', url, detail }, subject)(),
            description: `${subject}: ${detail}`,
        }),
    });

const enforceNoRedirect = (client: HttpClient.HttpClient, subject: string): HttpClient.HttpClient =>
    HttpClient.transform(client, (responseEffect, request) =>
        Effect.gen(function* () {
            const currentInit = yield* Effect.serviceOption(FetchHttpClient.RequestInit);
            if (Option.isSome(currentInit) && currentInit.value.redirect !== undefined && currentInit.value.redirect !== 'manual') {
                return yield* violationError(request, request.url, `redirect mode "${currentInit.value.redirect}" is forbidden; must be "manual"`, subject);
            }
            const nextInit: globalThis.RequestInit = Option.match(currentInit, {
                onNone: () => ({ redirect: 'manual' }),
                onSome: (init) => ({ ...init, redirect: 'manual' }),
            });
            const response = yield* Effect.provideService(responseEffect, FetchHttpClient.RequestInit, nextInit);
            const expected = canonicalUrl(request);
            if (Option.isSome(expected) && response.url !== '' && response.url !== expected.value) {
                return yield* violationError(request, response.url, `response redirected from ${expected.value}`, subject);
            }
            return response;
        }),
    );

const layerNoRedirectFetchClient = (subject: string): Layer.Layer<HttpClient.HttpClient> => Layer.effect(HttpClient.HttpClient, HttpClient.HttpClient.pipe(Effect.map((client) => enforceNoRedirect(client, subject)))).pipe(Layer.provide(FetchHttpClient.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { enforceNoRedirect, layerNoRedirectFetchClient };
