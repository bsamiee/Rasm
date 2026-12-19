import { createServer } from 'node:http';
import { make } from '@effect/platform-node/NodeHttpServer';
import { Array, type Duration, Effect, HashMap, Option, Ref } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveRemoteCache = Effect.fnUntraced(function* (roundTrip: Duration.Input) {
    const state = yield* Ref.make({ objects: HashMap.empty<string, Uint8Array>(), stored: Array.empty<number>(), served: Array.empty<number>() });
    const listener = createServer();
    const server = yield* make(() => listener, { host: '127.0.0.1', port: 0, disablePreemptiveShutdown: true });
    yield* Effect.addFinalizer(() => Effect.sync(() => listener.closeAllConnections()));
    const routes = HttpRouter.addAll([
        HttpRouter.route('DELETE', '/v1/cache', Ref.update(state, (held) => ({ ...held, objects: HashMap.empty() })).pipe(Effect.as(HttpServerResponse.empty({ status: 204 })))),
        HttpRouter.route('PUT', '/v1/cache/:hash', (request) =>
            request.arrayBuffer.pipe(
                Effect.map((body) => new Uint8Array(body)),
                Effect.flatMap((bytes) => Ref.update(state, ({ objects, stored, served }) => ({ objects: HashMap.set(objects, request.url, bytes), stored: [...stored, bytes.byteLength], served }))),
                Effect.as(HttpServerResponse.empty({ status: 200 })),
            ),
        ),
        HttpRouter.route('GET', '/v1/cache/:hash', ({ url }) =>
            Ref.modify(state, (held) => held.objects.pipe(HashMap.get(url), Option.match({ onNone: () => [HttpServerResponse.empty({ status: 404 }), held] as const, onSome: (bytes) => [HttpServerResponse.uint8Array(bytes), { ...held, served: [...held.served, bytes.byteLength] }] as const }))),
        ),
    ]);
    yield* server.serve(Effect.delay(yield* HttpRouter.toHttpEffect(routes), roundTrip));
    const address = HttpServer.formatAddress(server.address);
    return { variables: { NX_SELF_HOSTED_REMOTE_CACHE_SERVER: address, NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN: 'benchmark' }, reset: new URL('/v1/cache', address).href, transfers: Ref.get(state) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveRemoteCache };
