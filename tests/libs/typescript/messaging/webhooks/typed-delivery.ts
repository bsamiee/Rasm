import { Endpoint } from '@rasm/webhooks/endpoint';
import { Scheme } from '@rasm/webhooks/signing/scheme';
import { Effect, Layer, Schema, type Scope, Struct } from 'effect';
import { FetchHttpClient, HttpClient, type HttpClientRequest, HttpEffect, type HttpServerRequest, type HttpServerResponse } from 'effect/http';
import { Fixture } from '#/signed-request';

// --- [MODELS] --------------------------------------------------------------------------

const TypedEvent = Schema.Struct({ type: Schema.Literals(['order.created', 'order.cancelled']), id: Schema.String });

// --- [EXPORTS] -------------------------------------------------------------------------

export const DeliveryFixture = {
    url: 'https://hooks.test/sender',
    send: (request: HttpClientRequest.HttpClientRequest) => request.pipe(HttpClient.execute, Effect.map(Struct.get('status'))),
    transport: <E>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, HttpServerRequest.HttpServerRequest | Scope.Scope>) => {
        const fetching = Effect.map(Effect.context<never>(), (context) => {
            const served = HttpEffect.toWebHandlerWith<never, HttpServerRequest.HttpServerRequest | Scope.Scope>(context)(app);
            return (...request: Parameters<typeof fetch>) => served(new Request(...request));
        });
        return Layer.provide(FetchHttpClient.layer, Layer.effect(FetchHttpClient.Fetch, fetching));
    },
    endpoint: Endpoint.make({ protocol: Scheme.standard, payload: TypedEvent, tolerance: Fixture.tolerance, eventType: Struct.get('type') }),
};
