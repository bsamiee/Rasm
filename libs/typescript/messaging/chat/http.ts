import { Effect, Layer, Option } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientError, HttpClientRequest } from 'effect/http';
import { ChatRuntimeError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ChatHttp = {
    noRedirect: (client: HttpClient.HttpClient, subject: string): HttpClient.HttpClient =>
        HttpClient.transform(client, (response, request) => {
            const violation = (url: string, detail: string) => new HttpClientError.HttpClientError({ reason: new HttpClientError.TransportError({ request, cause: ChatRuntimeError.of({ _tag: 'RedirectPolicyViolation', url, detail }, subject)(), description: `${subject}: ${detail}` }) });
            return Effect.serviceOption(FetchHttpClient.RequestInit).pipe(
                Effect.tap((init) =>
                    init.pipe(
                        Option.flatMapNullishOr(({ redirect }) => redirect),
                        Option.filter((redirect) => redirect !== 'manual'),
                        Option.map((redirect) => violation(request.url, `redirect mode "${redirect}" is forbidden; must be "manual"`)),
                        Effect.transposeOption,
                    ),
                ),
                Effect.flatMap((init) => Effect.provideService(response, FetchHttpClient.RequestInit, { ...Option.getOrUndefined(init), redirect: 'manual' })),
                Effect.tap((answer) =>
                    request.pipe(
                        HttpClientRequest.toUrl,
                        Option.map(({ origin, pathname, search }) => `${origin}${pathname}${search}`),
                        Option.filter((expected) => answer.url !== '' && answer.url !== expected),
                        Option.map((expected) => violation(answer.url, `response redirected from ${expected}`)),
                        Effect.transposeOption,
                    ),
                ),
            );
        }),
    layerNoRedirect: (subject: string): Layer.Layer<HttpClient.HttpClient> =>
        HttpClient.HttpClient.pipe(
            Effect.map((client) => ChatHttp.noRedirect(client, subject)),
            Layer.effect(HttpClient.HttpClient),
            Layer.provide(FetchHttpClient.layer),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatHttp };
