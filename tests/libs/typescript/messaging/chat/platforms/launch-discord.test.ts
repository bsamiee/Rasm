import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layerWebSocketConstructor } from '@effect/platform-node/NodeWS';
import { assert, it } from '@effect/vitest';
import { launchDiscord } from '@rasm/chat/platforms/launch-discord';
import { DiscordConfig } from 'dfx';
import { DiscordLive } from 'dfx/gateway';
import { Array, Effect, Layer, Number, Redacted, Ref } from 'effect';
import { HttpClient, HttpClientResponse, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';

// --- [FIXTURES] ------------------------------------------------------------------------

const openGateway = Effect.fnUntraced(function* (codes: Array.NonEmptyReadonlyArray<number>) {
    const connections = yield* Ref.make(0);
    const closing = Effect.gen(function* () {
        const connection = yield* Ref.getAndUpdate(connections, Number.increment);
        const { reader, writer } = yield* HttpServerRequest.HttpServerRequest.use(({ upgrade }) => upgrade);
        const [{ write }] = yield* Effect.all([writer, reader]);
        yield* write(new Socket.CloseEvent(codes[connection] ?? Array.lastNonEmpty(codes)));
        return HttpServerResponse.empty();
    });
    yield* HttpRouter.serve(HttpRouter.add('GET', '/', closing), { disableLogger: true, disableListenLog: true }).pipe(Layer.build);
    const url = yield* HttpServer.HttpServer.useSync(({ address }) => NetAddress.formatUrlUnsafe(address, 'ws'));
    const local = Layer.effect(
        Socket.WebSocketConstructor,
        Effect.map(Socket.WebSocketConstructor, (open) => () => open(url)),
    ).pipe(Layer.provide(layerWebSocketConstructor));
    return { connections: Ref.get(connections), local };
});

const unauthorizedClient = Layer.succeed(
    HttpClient.HttpClient,
    HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, new Response(null, { status: 401 })))),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reconnects a bot Discord dropped, and ends it with its shards once Discord refuses its token',
    Effect.fnUntraced(function* () {
        const { connections, local } = yield* openGateway([4000, 4004]);
        const isReleased = yield* Ref.make(false);
        const bot = Layer.effectDiscard(Effect.addFinalizer(() => Ref.set(isReleased, true))).pipe(Layer.provideMerge(DiscordLive), Layer.provide([DiscordConfig.layer({ token: Redacted.make('revoked') }), unauthorizedClient]));
        const { platform, op, reason } = yield* launchDiscord(bot).pipe(Effect.provide(local), Effect.flip);
        assert.deepStrictEqual([platform, op, reason._tag, 'detail' in reason && reason.detail], ['discord', 'gateway', 'Unauthenticated', 'gateway_4004']);
        assert.deepStrictEqual([yield* connections, yield* Ref.get(isReleased)], [2, true]);
    }, Effect.provide(layerTest)),
);
