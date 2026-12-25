import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { Discovery } from '@rasm/rpc/discovery';
import { RpcError } from '@rasm/rpc/errors';
import { Cause, Context, Effect, Exit, Layer, Schema } from 'effect';
import { HttpBody, HttpClient, HttpIncomingMessage, HttpRouter } from 'effect/http';
import { Rpc, RpcGroup, RpcSerialization, RpcServer } from 'effect/rpc';

// --- [FIXTURES] ------------------------------------------------------------------------

const Catalog = RpcGroup.make(Rpc.make('find', { payload: { id: Schema.String }, error: RpcError.JsonRpc }));
const info = { title: 'Catalog', version: '1.0.0', description: undefined };

const serve = RpcServer.layerHttp({ group: Catalog.merge(Discovery), path: '/rpc', protocol: 'http' }).pipe(
    Layer.merge(Discovery.layerRoute(Catalog, { path: '/openrpc.json', info })),
    Layer.provide([Catalog.toLayer({ find: () => Effect.void }), Discovery.layer(Catalog, { info }), RpcSerialization.layerNdJsonRpc()]),
    (routes) => HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }),
    Layer.provideMerge(layerTest),
    Layer.build,
    Effect.map(Context.get(HttpClient.HttpClient)),
);

const readJson = HttpIncomingMessage.schemaBodyJson(Schema.Json);

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ params: '' }, { params: ',"params":[]' }, { params: ',"params":{}' }])(
    'rpc.discover called with $params answers with the document its route serves',
    Effect.fnUntraced(function* ({ params }) {
        const http = yield* serve;
        const document = yield* http.get('/openrpc.json').pipe(Effect.flatMap(readJson));
        const discovered = yield* http.post('/rpc', { body: HttpBody.text(`{"jsonrpc":"2.0","id":"d1","method":"rpc.discover"${params}}\n`, 'application/json') }).pipe(Effect.flatMap(readJson));
        assert.deepStrictEqual(discovered, { jsonrpc: '2.0', id: 'd1', result: document });
    }),
);

it.live(
    'the document lists the code of each reason a procedure can fail with',
    Effect.fnUntraced(function* () {
        const http = yield* serve;
        const { methods } = yield* http.get('/openrpc.json').pipe(Effect.flatMap(HttpIncomingMessage.schemaBodyJson(Schema.Struct({ methods: Schema.Tuple([Schema.Struct({ errors: Schema.Array(Schema.Struct({ code: Schema.Int })) })]) }))));
        assert.sameMembers(
            methods[0].errors.map(({ code }) => code),
            [-32_001, -32_003, -32_004, -32_602, -32_054, -32_029, -32_053],
        );
    }),
);

it.effect(
    'layerRoute refuses the path of a WebSocket server',
    Effect.fnUntraced(function* () {
        const routes = RpcServer.layerHttp({ group: Catalog, path: '/rpc', protocol: 'websocket' }).pipe(Layer.merge(Discovery.layerRoute(Catalog, { path: '/rpc', info })), Layer.provide([Catalog.toLayer({ find: () => Effect.void }), RpcSerialization.layerNdjson, HttpRouter.layer]));
        const served = yield* routes.pipe(Layer.build, Effect.exit);
        assert.include(Exit.match(served, { onSuccess: () => 'served', onFailure: Cause.pretty }), "Method 'GET' already declared for route '/rpc'");
    }),
);
