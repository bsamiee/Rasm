import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { assert, it } from '@effect/vitest';
import { DiscordGatewaySocket } from '@rasm/chat/platforms/discord-gateway-socket';
import { Effect, Fiber, Layer, Schema } from 'effect';
import { Socket } from 'effect/socket';

// --- [FIXTURES] ------------------------------------------------------------------------

const openGateway = Effect.gen(function* () {
    const server = yield* Effect.acquireDisposable(Effect.sync(() => createServer()));
    server.on('upgrade', ({ headers, url = '' }, socket) => {
        const accept = createHash('sha1').update(`${headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest('base64');
        const code = Number(url.slice(1));
        socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
        socket.resume();
        socket.end(Uint8Array.of(0x88, 2, code >> 8, code & 0xff));
    });
    yield* Effect.promise(() => once(server.listen(0, '127.0.0.1'), 'listening'));
    const { port } = yield* Schema.decodeUnknownEffect(Schema.Struct({ port: Schema.Port }))(server.address());
    return (code: number) => `ws://127.0.0.1:${port}/${code}`;
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'names the close code no reconnect can outlast, passing over one that a reconnect does',
    Effect.fnUntraced(
        function* () {
            const closing = yield* openGateway;
            const { refusal } = yield* DiscordGatewaySocket;
            const open = yield* Socket.WebSocketConstructor;
            const close = (code: number) =>
                Effect.callback<void>((resume) => {
                    open(closing(code)).addEventListener('close', () => resume(Effect.void));
                });
            const refused = yield* Effect.forkChild(refusal, { startImmediately: true });
            yield* close(4000);
            assert.isUndefined(refused.pollUnsafe());
            yield* close(4004);
            assert.strictEqual(yield* Fiber.join(refused), 4004);
        },
        Effect.provide(DiscordGatewaySocket.layer.pipe(Layer.provide(Socket.layerWebSocketConstructorGlobal))),
    ),
);
