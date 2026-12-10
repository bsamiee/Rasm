import { createServer } from 'node:http';
import { layerFetch } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertInstanceOf, assertTrue } from '@effect/vitest/utils';
import { Endpoint } from '@rasm/rpc/endpoint';
import { RpcError } from '@rasm/rpc/errors';
import { Cause, Context, Effect, Layer, Schema, Stream } from 'effect';
import { HttpBody, HttpClient, HttpIncomingMessage, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { OpenRpc, Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [MODELS] --------------------------------------------------------------------------

const Discovery = Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.String, result: Schema.Json });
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
        assert.deepStrictEqual(spec.info, { title: 'Catalog', version: '1.2.3', description: undefined });
        assert.sameMembers(
            spec.methods.map(({ name }) => name),
            ['getItem', 'streamItems', 'ping'],
        );
        assert.isDefined(spec.components.schemas['Item']);
        const getItem = spec.methods.find((method) => method.name === 'getItem');
        const streamItems = spec.methods.find((method) => method.name === 'streamItems');
        assert.strictEqual(getItem?.summary, 'Fetch item by ID');
        const errors = getItem?.errors;
        assertDefined(errors);
        assert.sameMembers(
            errors.map(({ code }) => code),
            [-32_001, -32_003, -32_004, -32_602, -32_054, -32_029, -32_053],
        );
        assert.deepStrictEqual(streamItems?.['x-effect-stream']?.itemSchema, { $ref: '#/components/schemas/Item' });
        assert.strictEqual(streamItems?.['x-effect-stream']?.encoding, 'effect-jsonrpc');
    });

    it('preserves explicit OpenRPC errors rather than augmenting them with default RpcError codes', () => {
        const errors = [{ code: 123, message: 'Catalog unavailable' }];
        const group = RpcGroup.make(Rpc.make('read', { error: RpcError }).annotate(OpenRpc.Errors, errors), Rpc.make('write', { error: RpcError }));
        const method = Endpoint.make(group)
            .openRpc()
            .methods.find(({ name }) => name === 'read');
        assert.deepStrictEqual(method?.errors, errors);
        const overridden = Endpoint.make(group.annotate(OpenRpc.Errors, [{ code: 456, message: 'Failure' }])).openRpc();
        assert.deepStrictEqual(overridden.methods.find(({ name }) => name === 'write')?.errors, [{ code: 456, message: 'Failure' }]);
    });

    it.live(
        'serves HTTP RPC, OpenRPC GET discovery, and rpc.discover with clientHttp',
        Effect.fnUntraced(function* () {
            const api = Endpoint.make(ApiRpcs, {
                info: { title: 'Catalog', version: '1.0.0', description: undefined },
                serialization: RpcSerialization.layerNdJsonRpc(),
            });
            const routes = api.serveHttp({ path: '/rpc', discoveryPath: '/openrpc.json', discoverMethod: true }).pipe(Layer.provide(ApiHandlers));
            const services = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layer(createServer, { port: 0 })), Layer.build);
            const { address } = Context.get(services, HttpServer.HttpServer);
            assertTrue(NetAddress.isInetAddress(address), 'the HTTP RPC listener must bind to an IP address');

            const client = yield* api.clientHttp(`http://127.0.0.1:${address.port}/rpc`).pipe(Effect.provide(layerFetch));
            assert.deepStrictEqual(yield* client.getItem({ id: 'abc' }), { id: 'abc', count: 3 });
            const missing = yield* Effect.flip(client.getItem({ id: 'missing' }));
            assertInstanceOf(missing, RpcError);
            assert.deepStrictEqual(missing.reason, { _tag: 'NotFound', resource: 'missing' });

            const httpClient = yield* Effect.provide(HttpClient.HttpClient, layerFetch);
            const docResponse = yield* httpClient.get(`http://127.0.0.1:${address.port}/openrpc.json`);
            const document = yield* HttpIncomingMessage.schemaBodyJson(Schema.Json)(docResponse);
            assert.strictEqual(docResponse.status, 200);

            const discoverRes = yield* httpClient.post(`http://127.0.0.1:${address.port}/rpc`, { body: HttpBody.text('{"jsonrpc":"2.0","id":"d1","method":"rpc.discover"}\n', 'application/json') });
            const discovered = yield* HttpIncomingMessage.schemaBodyJson(Discovery)(discoverRes);
            assert.strictEqual(discoverRes.status, 200);
            assert.deepStrictEqual(discovered, { jsonrpc: '2.0', id: 'd1', result: document });
        }, Effect.scoped),
    );

    it.effect(
        'refuses a discovery GET path that collides with its WebSocket route',
        Effect.fnUntraced(function* () {
            const routes = Endpoint.make(ApiRpcs).serveHttp({ path: '/rpc', protocol: 'websocket', discoveryPath: '/rpc' });
            const refused = yield* routes.pipe(Layer.provide([ApiHandlers, HttpRouter.layer]), Layer.build, Effect.flip);
            assertInstanceOf(refused, Cause.IllegalArgumentError);
            assert.strictEqual(refused.message, 'discoveryPath "/rpc" collides with WebSocket GET route "/rpc"');
        }),
    );

    it.live(
        'serves WebSocket RPC and connects via clientWebSocket',
        Effect.fnUntraced(function* () {
            const api = Endpoint.make(ApiRpcs, { serialization: RpcSerialization.layerSchemaBinary() });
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
});
