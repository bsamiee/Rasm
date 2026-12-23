import { layerFetch } from '@effect/platform-node/NodeHttpClient';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Endpoint } from '@rasm/rpc/endpoint';
import { RpcError } from '@rasm/rpc/errors';
import { Cause, Context, Effect, Layer, Schema, Stream } from 'effect';
import { HttpBody, HttpClient, HttpIncomingMessage, HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { OpenRpc, Rpc, RpcGroup, RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';

// --- [TYPES] ---------------------------------------------------------------------------

const Item = Schema.Struct({ id: Schema.String, count: Schema.Int });

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('find', { payload: { id: Schema.String }, success: Item, error: RpcError }), Rpc.make('watch', { payload: { count: Schema.Int }, success: Item, stream: true }));

const handlers = Catalog.toLayer({ find: ({ id }) => (id === 'missing' ? RpcError.of({ _tag: 'NotFound', resource: id }, 'find') : Effect.succeed({ id, count: 3 })), watch: ({ count }) => Stream.range(1, count).pipe(Stream.map((index) => ({ id: `item-${index}`, count: index }))) });

const serve = (routes: ReturnType<Endpoint<RpcGroup.Rpcs<typeof Catalog>>['serveHttp']>) => HttpRouter.serve(routes.pipe(Layer.provide(handlers)), { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { schema: 'RpcError', error: RpcError, documented: RpcError.openRpcErrors },
    { schema: 'a union holding RpcError', error: Schema.Union([Schema.String, RpcError]), documented: RpcError.openRpcErrors },
    { schema: 'a suspended RpcError', error: Schema.suspend(() => RpcError), documented: RpcError.openRpcErrors },
    { schema: 'another error', error: Schema.String, documented: undefined },
])('openRpc lists the errors of a method failing with $schema', ({ error, documented }) => {
    const { methods } = Endpoint.make(RpcGroup.make(Rpc.make('find', { error }))).openRpc();
    assert.deepStrictEqual(
        methods.map(({ errors }) => errors),
        [documented],
    );
});

it('openRpc keeps errors annotated on a method or on its group', () => {
    const methodErrors = [{ code: 123, message: 'Catalog unavailable' }];
    const groupErrors = [{ code: 456, message: 'Failure' }];
    const group = RpcGroup.make(Rpc.make('find', { error: RpcError }).annotate(OpenRpc.Errors, methodErrors), Rpc.make('remove', { error: RpcError }));
    const [unannotated, annotated] = [group, group.annotate(OpenRpc.Errors, groupErrors)].map((documented) =>
        Endpoint.make(documented)
            .openRpc()
            .methods.map(({ errors }) => errors),
    );
    assert.deepStrictEqual(unannotated, [methodErrors, RpcError.openRpcErrors]);
    assert.deepStrictEqual(annotated, [methodErrors, groupErrors]);
});

it.live(
    'HTTP client receives results and typed errors',
    Effect.fnUntraced(function* () {
        const catalog = Endpoint.make(Catalog);
        const { address } = Context.get(yield* serve(catalog.serveHttp({ path: '/rpc' })), HttpServer.HttpServer);
        const client = yield* catalog.clientHttp(`${HttpServer.formatAddress(address)}/rpc`).pipe(Effect.provide(layerFetch));
        assert.deepStrictEqual(yield* client.find({ id: 'abc' }), { id: 'abc', count: 3 });
        const missing = yield* Effect.flip(client.find({ id: 'missing' }));
        assertInstanceOf(missing, RpcError);
        assert.deepStrictEqual(missing.reason, { _tag: 'NotFound', resource: 'missing' });
    }),
);

it.live(
    'WebSocket client receives every element of a stream',
    Effect.fnUntraced(function* () {
        const catalog = Endpoint.make(Catalog, { serialization: RpcSerialization.layerSchemaBinary() });
        const { address } = Context.get(yield* serve(catalog.serveHttp({ path: '/rpc', protocol: 'websocket' })), HttpServer.HttpServer);
        const client = yield* catalog.clientWebSocket(`${NetAddress.formatUrlUnsafe(address, 'ws')}/rpc`).pipe(Effect.provide(Socket.layerWebSocketConstructorGlobal));
        assert.deepStrictEqual(yield* Stream.runCollect(client.watch({ count: 2 })), [
            { id: 'item-1', count: 1 },
            { id: 'item-2', count: 2 },
        ]);
    }),
);

it.live(
    'rpc.discover answers with the document its discovery path serves',
    Effect.fnUntraced(function* () {
        const catalog = Endpoint.make(Catalog, { info: { title: 'Catalog', version: '1.0.0', description: undefined }, serialization: RpcSerialization.layerNdJsonRpc() });
        const http = Context.get(yield* serve(catalog.serveHttp({ path: '/rpc', discoveryPath: '/openrpc.json', discoverMethod: true })), HttpClient.HttpClient);
        const document = yield* http.get('/openrpc.json').pipe(Effect.flatMap(HttpIncomingMessage.schemaBodyJson(Schema.Json)));
        const discovered = yield* http.post('/rpc', { body: HttpBody.text('{"jsonrpc":"2.0","id":"d1","method":"rpc.discover"}\n', 'application/json') }).pipe(Effect.flatMap(HttpIncomingMessage.schemaBodyJson(Schema.Json)));
        assert.deepStrictEqual(discovered, { jsonrpc: '2.0', id: 'd1', result: document });
    }),
);

it.effect.each([
    { conflict: 'a discovery path on its WebSocket route', routes: Endpoint.make(Catalog).serveHttp({ path: '/rpc', protocol: 'websocket', discoveryPath: '/rpc' }) },
    {
        conflict: 'a second rpc.discover',
        routes: Endpoint.make(Catalog.add(Rpc.make('rpc.discover')))
            .serveHttp({ path: '/rpc', discoverMethod: true })
            .pipe(Layer.provide(RpcGroup.make(Rpc.make('rpc.discover')).toLayer({ 'rpc.discover': () => Effect.void }))),
    },
])(
    'serveHttp refuses $conflict',
    Effect.fnUntraced(function* ({ routes }) {
        assertInstanceOf(yield* routes.pipe(Layer.provide([handlers, HttpRouter.layer]), Layer.build, Effect.flip), Cause.IllegalArgumentError);
    }),
);
