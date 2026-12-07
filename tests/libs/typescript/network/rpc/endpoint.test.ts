import { createServer } from 'node:http';
import { layerFetch } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Endpoint } from '@rasm/rpc/endpoint';
import { RpcError } from '@rasm/rpc/errors';
import { Serialization } from '@rasm/rpc/serialization';
import { Context, Effect, Layer, Metric, Schema, Stream } from 'effect';
import { HttpBody, HttpClient, HttpIncomingMessage, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { OpenRpc, Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [MODELS] --------------------------------------------------------------------------

const Discovery = Schema.Struct({ openrpc: Schema.String });
const Item = Schema.Struct({ id: Schema.String, count: Schema.Int }).annotate({ identifier: 'Item' });

const ApiRpcs = RpcGroup.make(Rpc.make('getItem', { payload: { id: Schema.String }, success: Item, error: RpcError }).annotate(OpenRpc.Summary, 'Fetch item by ID'), Rpc.make('streamItems', { payload: { count: Schema.Int }, success: Item, error: RpcError, stream: true }), Rpc.make('ping', { success: Schema.String }));

const ApiHandlers = ApiRpcs.toLayer({
    getItem: ({ id }) => (id === 'missing' ? RpcError.of({ _tag: 'NotFound', resource: id }, 'getItem') : Effect.succeed({ id, count: 3 })),
    streamItems: ({ count }) => Stream.fromIterable(Array.from({ length: count }, (_, index) => ({ id: `item-${index}`, count: index }))),
    ping: () => Effect.succeed('pong'),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Endpoint, () => {
    it('generates OpenRPC 1.3.2 spec with shared components.schemas, RpcError codes, and x-effect-stream', () => {
        const api = Endpoint.make(ApiRpcs, {
            info: { title: 'Catalog', version: '1.2.3', description: undefined },
            servers: [{ name: 'local', url: 'http://localhost:3000/rpc', summary: undefined }],
        });
        const spec = api.openRpc();
        assert.strictEqual(spec.openrpc, '1.3.2');
        assert.strictEqual(spec.info.title, 'Catalog');
        assert.strictEqual(spec.methods.length, 3);
        assert.isDefined(spec.components.schemas['Item']);
        const getItem = spec.methods.find((method) => method.name === 'getItem');
        const streamItems = spec.methods.find((method) => method.name === 'streamItems');
        assert.strictEqual(getItem?.summary, 'Fetch item by ID');
        assert.strictEqual(getItem?.errors?.length, 7);
        assert.isDefined(streamItems?.['x-effect-stream']);
        assert.strictEqual(api.openRpc(), spec);
    });

    it.live(
        'serves HTTP RPC, OpenRPC GET discovery, and rpc.discover with clientHttp',
        Effect.fnUntraced(function* () {
            const api = Endpoint.make(ApiRpcs, {
                info: { title: 'Catalog', version: '1.0.0', description: undefined },
                serialization: RpcSerialization.layerNdJsonRpc(),
                telemetry: true,
            });
            const routes = api.serveHttp({ path: '/rpc', discoveryPath: '/openrpc.json', discoverMethod: true }).pipe(Layer.provide(ApiHandlers));
            const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layer(createServer, { port: 0 })), Layer.build);
            const { address } = Context.get(services, HttpServer.HttpServer);
            assertTrue(NetAddress.isInetAddress(address), 'the HTTP RPC listener must bind to an IP address');

            const client = yield* api.clientHttp(`http://127.0.0.1:${address.port}/rpc`).pipe(Effect.provide(layerFetch));
            assert.deepStrictEqual(yield* client.getItem({ id: 'abc' }), { id: 'abc', count: 3 });
            const missing = yield* Effect.flip(client.getItem({ id: 'missing' }));
            assert.strictEqual(missing._tag, 'RpcError');

            const httpClient = yield* Effect.provide(HttpClient.HttpClient, layerFetch);
            const docResponse = yield* httpClient.get(`http://127.0.0.1:${address.port}/openrpc.json`);
            const document = yield* HttpIncomingMessage.schemaBodyJson(Discovery)(docResponse);
            assert.strictEqual(document.openrpc, '1.3.2');

            const discoverRes = yield* httpClient.post(`http://127.0.0.1:${address.port}/rpc`, { body: HttpBody.text('{"jsonrpc":"2.0","id":"d1","method":"rpc.discover"}\n', 'application/json') });
            const discoverText = yield* discoverRes.text;
            assert.isTrue(discoverText.includes('"openrpc":"1.3.2"'));
        }, Effect.scoped),
    );

    it.live(
        'serves WebSocket RPC over MessagePack and connects via clientWebSocket',
        Effect.fnUntraced(function* () {
            const api = Endpoint.make(ApiRpcs, { serialization: Layer.succeed(RpcSerialization.RpcSerialization, Serialization.msgpack()), telemetry: true });
            const routes = api.serveHttp({ path: '/ws', protocol: 'websocket' }).pipe(Layer.provide(ApiHandlers));
            const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layer(createServer, { port: 0 })), Layer.build);
            const { address } = Context.get(services, HttpServer.HttpServer);
            assertTrue(NetAddress.isInetAddress(address), 'the WebSocket RPC listener must bind to an IP address');

            const client = yield* api.clientWebSocket(`ws://127.0.0.1:${address.port}/ws`).pipe(Effect.provide(Socket.layerWebSocketConstructorGlobal));
            const items = yield* Stream.runCollect(client.streamItems({ count: 2 }));
            assert.deepStrictEqual(items, [
                { id: 'item-0', count: 0 },
                { id: 'item-1', count: 1 },
            ]);
        }, Effect.scoped),
    );

    it.effect(
        'records both server and client telemetry histograms in testClient',
        Effect.fnUntraced(function* () {
            const api = Endpoint.make(ApiRpcs, { telemetry: true });
            const client = yield* api.testClient().pipe(Effect.provide(ApiHandlers));
            assert.strictEqual(yield* client.ping(), 'pong');
            const snapshot = yield* Metric.snapshot;
            const ids = new Set(snapshot.map((entry) => entry.id));
            assert.isTrue(ids.has('rpc.server.call.duration'));
            assert.isTrue(ids.has('rpc.client.call.duration'));
        }, Effect.scoped),
    );
});
