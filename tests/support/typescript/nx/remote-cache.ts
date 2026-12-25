import { createServer } from 'node:http';
import { make } from '@effect/platform-node/NodeHttpServer';
import { Array, Effect, HashMap, Option, Stream, SubscriptionRef } from 'effect';
import { HttpRouter, HttpServer, type HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveRemoteCache = Effect.fnUntraced(function* (answering: (answer: Effect.Effect<HttpServerResponse.HttpServerResponse>, request: HttpServerRequest.HttpServerRequest) => Effect.Effect<HttpServerResponse.HttpServerResponse>) {
    const state = yield* SubscriptionRef.make({ objects: HashMap.empty<string, Uint8Array>(), stored: Array.empty<number>(), served: Array.empty<number>() });
    const listener = createServer();
    const server = yield* make(() => listener, { host: '127.0.0.1', port: 0, disablePreemptiveShutdown: true });
    yield* Effect.addFinalizer(() => Effect.sync(() => listener.closeAllConnections()));
    const routes = HttpRouter.addAll([
        HttpRouter.route('DELETE', '/v1/cache', SubscriptionRef.update(state, (cache) => ({ ...cache, objects: HashMap.empty() })).pipe(Effect.as(HttpServerResponse.empty({ status: 204 })))),
        HttpRouter.route('PUT', '/v1/cache/:hash', (request) =>
            request.arrayBuffer.pipe(
                Effect.orDie,
                Effect.flatMap((body) => answering(SubscriptionRef.update(state, (cache) => ({ ...cache, objects: HashMap.set(cache.objects, request.url, new Uint8Array(body)), stored: [...cache.stored, body.byteLength] })).pipe(Effect.as(HttpServerResponse.empty({ status: 200 }))), request)),
            ),
        ),
        HttpRouter.route('GET', '/v1/cache/:hash', (request) =>
            answering(
                SubscriptionRef.modify(state, (cache) =>
                    cache.objects.pipe(HashMap.get(request.url), Option.match({ onNone: () => [HttpServerResponse.empty({ status: 404 }), cache] as const, onSome: (bytes) => [HttpServerResponse.uint8Array(bytes), { ...cache, served: [...cache.served, bytes.byteLength] }] as const })),
                ),
                request,
            ),
        ),
    ]);
    yield* server.serve(yield* HttpRouter.toHttpEffect(routes));
    const address = HttpServer.formatAddress(server.address);
    return {
        variables: { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: address, NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN: 'suite' },
        reset: new URL('/v1/cache', address).href,
        transfers: SubscriptionRef.get(state),
        holds: (results: number) =>
            SubscriptionRef.changes(state).pipe(
                Stream.filter(({ stored }) => stored.length >= results),
                Stream.runHead,
                Effect.asVoid,
            ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveRemoteCache };
