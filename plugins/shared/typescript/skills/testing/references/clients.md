# [CLIENTS]

## [01]-[CONTRACT_CLIENTS]

Each family runs its own server and client in one process, and what that skips needs a server on port 0:

| [INDEX] | [FAMILY] | [CLIENT]                                   | [IMPORT]          | [MISSES]                           |
| :-----: | :------- | :----------------------------------------- | :---------------- | :--------------------------------- |
|  [01]   | HttpApi  | `HttpApiTest.groups(Api, ids)`             | `effect/http-api` | Sockets, aborts, body draining     |
|  [02]   | MCP      | `McpTest.makeClient(layer, { protocols })` | `effect/ai`       | HTTP, sessions, server requests    |
|  [03]   | RPC      | `RpcTest.makeClient(group, { flatten })`   | `effect/rpc`      | Codecs, server `concurrency`       |
|  [04]   | Cluster  | `Entity.makeTestClient(entity, layer)`     | `effect/cluster`  | Codecs, storage, sharding          |
|  [05]   | Cluster  | `TestRunner.layer`                         | `effect/cluster`  | Runner transport, restarts         |
|  [06]   | Workflow | `WorkflowEngine.layerMemory`               | `effect/workflow` | Process restart                    |
|  [07]   | GraphQL  | `GraphQLClient.makeTest`, `layerTest`      | `effect/graphql`  | Codecs, middleware, partial errors |
|  [08]   | Chat     | `ChatTest.layer(options)`, `conformance`   | `effect/chat`     | Live platform drift                |

[HTTP_API]:
- `HttpApiTest.groups(Api, ['<group>'])` calls named groups whose handlers sit in context, beside `HttpServer.layerServices`

[MCP]:
- `McpTest.makeClient` takes a layer of registrations and serves it over the protocol named first in `protocols`, or by `protocolVersion`
- Queue `client.notifications` holds server notifications in wire order, where a changed tool list is awaited
- Server requests to a client (sampling, elicitation) go through HTTP
- Session headers, protocol headers, and host checks take a JSON-RPC body posted to `HttpRouter.toWebHandler(layer)`

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Layer, Schema } from 'effect';
import { McpProtocol, McpServer, McpTest, Tool, Toolkit } from 'effect/ai';

const FindOrder = Tool.make('FindOrder', {
    parameters: Schema.Struct({ id: Schema.String }),
    success: Schema.Struct({ total: Schema.Finite }),
});
const Orders = Toolkit.make(FindOrder);
const tools = McpServer.toolkit(Orders).pipe(Layer.provide(Orders.toLayer({ FindOrder: () => Effect.succeed({ total: 3 }) })));

it.effect(
    'answers with the order total',
    Effect.fnUntraced(function* () {
        const client = yield* McpTest.makeClient(tools, { protocols: [McpProtocol.v2025_11_25] });
        const { structuredContent } = yield* client.callTool({ name: FindOrder.name, arguments: { id: 'a' } });
        assert.deepStrictEqual(structuredContent, { total: 3 });
    }),
);
```

[RPC]:
- `RpcTest.makeClient` runs acknowledgments, interrupts, headers, and middleware over values that never pass a codec
- `{ disableFatalDefects: true }` returns a handler defect as the exit of its call, as a server built with that option does

[CLUSTER]:
- `Entity.makeTestClient(entity, layer)` takes `ShardingConfig.layer()` and keeps the concurrency an entity declares
- `TestRunner.layer` runs `Sharding` over in-memory storage, and `MessageStorage.MemoryDriver` shows its `journal` and `requests`

[WORKFLOW]:
- `WorkflowEngine.layerMemory` replays a body and reuses exits of finished activities
- `DurableClock` sleeps end as `TestClock` advances
- Recovery after a restart takes `ClusterWorkflowEngine.layer` over a stored `MessageStorage`

[GRAPHQL]:
- `GraphQLClient.makeTest(group)(handlers)` returns a client value and `layerTest(Service, group)(handlers)` its layer, dying on a missing handler
- Operations keep their middleware in the type, so a test provides it

[CHAT]:
- `ChatTest.layer({ capabilities })` provides `Chat` over a fake platform, narrowed to the capabilities a test names
- `ChatTest` drives events (`userPosts`, `click`, `command`, `submit`), reads `calls`, and injects failures (`failNext`, `refuseFiles`)
- Stream age, interaction deadlines, and follow-up expiry move with `TestClock`
- `ChatTest.conformance(options)` registers the cases every adapter must pass

## [02]-[SERVERS]

Sockets, aborts, upgrades, and unread bodies need a listening server, which `NodeHttpServer.layerTest` binds to port 0 beside a client prefixed with its origin:

```ts
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, layer } from '@effect/vitest';
import { Effect, Layer } from 'effect';
import { HttpClient, HttpRouter, HttpServerResponse } from 'effect/http';

const Health = HttpRouter.add('GET', '/health', HttpServerResponse.empty());
const served = Layer.provideMerge(HttpRouter.serve(Health, { disableListenLog: true, disableLogger: true }), layerTest);

layer(served, { excludeTestServices: true })('health', (it) => {
    it.effect(
        'answers without a body',
        Effect.fnUntraced(function* () {
            assert.strictEqual((yield* HttpClient.get('/health')).status, 204);
        }),
    );
});
```

- `HttpServer.layerTestClient` prefixes any `HttpClient` with the address of any `HttpServer`
- `layerServer(createServer, { port: 0 })` binds alone, so code reads the `address` of its `HttpServer` before it mounts an app

## [03]-[ROUTED_FETCH]

Outgoing requests meet a double at `FetchHttpClient.Fetch`, and a router serves as the peer:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Layer } from 'effect';
import { FetchHttpClient, HttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';

const Peer = HttpRouter.add('GET', '/orders/:id', Effect.map(HttpRouter.params, HttpServerResponse.jsonUnsafe));
const routed = Layer.effect(
    FetchHttpClient.Fetch,
    Effect.map(
        Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(Layer.provide(Peer, HttpServer.layerServices), { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        ),
        ({ handler }): typeof fetch =>
            (input, init) =>
                handler(new Request(input, init)),
    ),
);

it.effect(
    'reads an order from its peer',
    Effect.fnUntraced(
        function* () {
            const response = yield* HttpClient.get('https://orders.example/orders/a');
            assert.deepStrictEqual(yield* response.json, { id: 'a' });
        },
        Effect.provide(Layer.provide(FetchHttpClient.layer, routed)),
    ),
);
```

- `HttpEffect.toWebHandlerWith(context)` turns one handler into a `fetch` over the services of a test, its `TestClock` included
- Recorded peers key a cloned `Response` by method and URL, and an unknown key returns 404
