import { Effect, Layer, type Scope } from 'effect';
import { FetchHttpClient, HttpEffect, type HttpServerRequest, type HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const webHandlerClient = <E>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, HttpServerRequest.HttpServerRequest | Scope.Scope>) =>
    Layer.provide(
        FetchHttpClient.layer,
        Layer.effect(
            FetchHttpClient.Fetch,
            Effect.context<never>().pipe(
                Effect.map((context): typeof fetch => {
                    const serve = HttpEffect.toWebHandlerWith<never, HttpServerRequest.HttpServerRequest | Scope.Scope>(context)(app);
                    return (input, init) => serve(new Request(input, init));
                }),
            ),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { webHandlerClient };
