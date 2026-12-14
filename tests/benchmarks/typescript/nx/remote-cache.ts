import { createServer } from 'node:http';
import { make } from '@effect/platform-node/NodeHttpServer';
import { Cause, Duration, Effect, HashMap, Match, Option, Ref } from 'effect';
import { HttpServerRequest, HttpServerResponse } from 'effect/http';
import type { NetAddress } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CACHE_ROUTE = /^\/v1\/cache\/(?<hash>[A-Za-z0-9._-]+)$/u;
const INITIAL_STATE = {
    objects: HashMap.empty<string, Uint8Array>(),
    puts: 0,
    hits: 0,
    misses: 0,
    bytesStored: 0,
    bytesServed: 0,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundPort = Match.typeTags<NetAddress.SocketAddress>()({
    InetAddressV4: ({ port }) => Option.some(port),
    InetAddressV6: ({ port }) => Option.some(port),
    UnixPathAddress: () => Option.none<number>(),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RemoteCacheProxy = {
    open: Effect.fnUntraced(function* ({ token = 'rasm-bench-token', rttMs = 40 }: { readonly token?: string; readonly rttMs?: number } = {}) {
        const state = yield* Ref.make(INITIAL_STATE);
        const raw = createServer();
        const server = yield* make(() => raw, { host: '127.0.0.1', port: 0, disablePreemptiveShutdown: true });
        yield* Effect.addFinalizer(() => Effect.sync(() => raw.closeAllConnections()));
        const port = yield* boundPort(server.address).pipe(Effect.fromOption(() => new Cause.UnknownError(server.address, 'Remote cache proxy bound no TCP port')));
        const origin = `http://127.0.0.1:${port}`;
        const expectedAuth = `Bearer ${token}`;
        yield* server.serve(
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const { pathname } = new URL(request.url, origin);
                const hash = CACHE_ROUTE.exec(pathname)?.groups?.['hash'];
                return yield* Match.value({ pathname, hash, authorized: request.headers['authorization'] === expectedAuth }).pipe(
                    Match.when({ pathname: '/health' }, () => Effect.succeed(HttpServerResponse.jsonUnsafe({ status: 'ok' }))),
                    Match.when({ hash: Match.undefined }, () => Effect.succeed(HttpServerResponse.empty({ status: 404 }))),
                    Match.when({ authorized: false }, () => Effect.succeed(HttpServerResponse.empty({ status: 401 }))),
                    Match.when({ hash: Match.string }, ({ hash: key }) =>
                        Effect.andThen(
                            rttMs > 0 ? Effect.sleep(Duration.millis(rttMs)) : Effect.void,
                            Match.value(request.method).pipe(
                                Match.when('PUT', () =>
                                    request.arrayBuffer.pipe(
                                        Effect.map((buffer) => new Uint8Array(buffer)),
                                        Effect.tap((bytes) =>
                                            Ref.update(state, (current) => ({
                                                ...current,
                                                objects: HashMap.set(current.objects, key, bytes),
                                                puts: current.puts + 1,
                                                bytesStored: current.bytesStored + bytes.byteLength,
                                            })),
                                        ),
                                        Effect.as(HttpServerResponse.empty({ status: 200 })),
                                    ),
                                ),
                                Match.when('HEAD', () =>
                                    Ref.get(state).pipe(
                                        Effect.map(({ objects }) =>
                                            objects.pipe(
                                                HashMap.get(key),
                                                Option.match({
                                                    onNone: () => HttpServerResponse.empty({ status: 404 }),
                                                    onSome: (bytes) => HttpServerResponse.empty({ status: 200, headers: { 'content-type': 'application/octet-stream', 'content-length': `${bytes.byteLength}` } }),
                                                }),
                                            ),
                                        ),
                                    ),
                                ),
                                Match.when('GET', () =>
                                    Ref.modify(state, (current) =>
                                        current.objects.pipe(
                                            HashMap.get(key),
                                            Option.match({
                                                onNone: () => [Option.none<Uint8Array>(), { ...current, misses: current.misses + 1 }] as const,
                                                onSome: (bytes) => [Option.some(bytes), { ...current, hits: current.hits + 1, bytesServed: current.bytesServed + bytes.byteLength }] as const,
                                            }),
                                        ),
                                    ).pipe(
                                        Effect.map(
                                            Option.match({
                                                onNone: () => HttpServerResponse.empty({ status: 404 }),
                                                onSome: (bytes) => HttpServerResponse.uint8Array(bytes, { status: 200, contentType: 'application/octet-stream', headers: { 'content-length': `${bytes.byteLength}` } }),
                                            }),
                                        ),
                                    ),
                                ),
                                Match.orElse(() => Effect.succeed(HttpServerResponse.empty({ status: 405 }))),
                            ),
                        ),
                    ),
                    Match.orElse(() => Effect.succeed(HttpServerResponse.empty({ status: 404 }))),
                );
            }),
        );
        return {
            url: origin,
            rttMs,
            env: {
                NX_SELF_HOSTED_REMOTE_CACHE_SERVER: origin,
                NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN: token,
            } as const,
            stats: Ref.get(state).pipe(Effect.map(({ objects, ...counts }) => ({ ...counts, entries: HashMap.size(objects) }))),
            clear: Ref.set(state, INITIAL_STATE),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RemoteCacheProxy };
