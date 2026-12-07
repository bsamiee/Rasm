# [CLIENTS]

## [01]-[CONTRACT_CLIENTS]

In-memory contract clients execute each family's server and client code in one process, stopping at boundaries only real transports reach:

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
- `HttpApiTest.groups(Api, ['<group>'])` reads named group handlers from context and fails unhandled groups with an `Unhandled endpoint` defect
- Provide `HttpServer.layerServices` (`effect/http`) to supply `FileSystem`, `Etag.Generator`, `HttpPlatform`, and `Path`
- Calls run in a child scope kept open while streaming responses drain; test aborts, `499`, connection close, and unread bodies on port 0

[MCP]:
- `McpTest.makeClient` mounts `McpServer.layer` over an in-memory `RpcServer.Protocol`, serializing JSON-RPC frames as wire clients see them
- `protocolVersion` picks one adapter from `protocols` (first by default), failing `IllegalArgumentError` if absent
- Stateful adapters send `initialize` and `notifications/initialized` before returning; stateless adapters attach client metadata per request
- `client.notifications` queues notifications in wire order via `Stream.fromQueue`; test dynamic lists by reading once then awaiting `list_changed`
- `McpRequestContext` reaches every handler; `McpServerClient` requires all `protocols` to be stateful; test server-to-client requests over HTTP
- Post JSON-RPC to `HttpRouter.toWebHandler(layer)` to test session headers, protocol headers, and host checks without sockets:

```ts
const client = yield* McpTest.makeClient(Layer.provide(app(probe), Server.layer), { protocols: [McpProtocol.v2025_11_25] });
```

`app(probe)` registers tools and resources over a `Probe` service of queues and refs, and `Server.layer` is the server under test.

[RPC]:
- `RpcTest.makeClient` connects `RpcClient.makeNoSerialization` to `RpcServer.makeNoSerialization`, running acks, interrupts, headers, and middleware
- Values cross undecoded and server calls run unbounded; test schema transforms, decode errors, and `concurrency: 1` ordering on port 0
- Pass `{ disableFatalDefects: true }` to match production servers returning defects as call exits

[CLUSTER]:
- `Entity.makeTestClient(entity, layer)` needs `ShardingConfig.layer()`, honors entity `concurrency` (1 default), and dies if the entity is missing
- `TestRunner.layer` runs `Sharding` over `MessageStorage.layerMemory`; inspect `MemoryDriver` (`journal`, `requests`, `requestsByPrimaryKey`)

[WORKFLOW]:
- `WorkflowEngine.layerMemory` replays workflow bodies and caches activity exits by execution id, name, and attempt
- `DurableClock` sleeps advance via `TestClock` under `it.effect`; test restart recovery over `ClusterWorkflowEngine.layer` backed by `MessageStorage`

[GRAPHQL]:
- `GraphQLClient.makeTest(group)(handlers)` builds a client value and `layerTest(Service, group)(handlers)` builds a layer; missing handlers die
- `{ partial: true }` returns `{ data, errors: [] }` and subscriptions never retry; test codecs, middleware, and errors via `GraphQLProtocol`
- Generated methods keep middleware service requirements, which tests provide even when mock handlers ignore them

[CHAT]:
- `ChatTest.layer(options)` provides `Chat`, `Registry`, and a fake adapter with all capabilities enabled unless narrowed by `capabilities`
- `ChatTest` offers `userPosts`, `deliver`, `click`, `command`, `submit`, `interact`, `calls`, `failNext(op, reason, options)`, and `refuseFiles`
- Stream age, 3-second interaction deadlines, and follow-up expiration read `Clock`, advancing under `TestClock`
- `ChatTest.conformance(options)` checks ops, limits, retries, and `Unsupported` inversions (`retries/retrySafe` uses `excludeTestServices: true`)
- `checkMessage`, `checkEvent`, and `checkInteraction` verify invariants in unit and live runs

## [02]-[SERVERS]

Listen on ephemeral port 0 when testing sockets, aborts, upgrades, reconnects, or multi-process peers, reading the bound port from `HttpServer.address`:
- `NodeHttpServer.layerTest` (`@effect/platform-node`) binds `127.0.0.1:0` and supplies `HttpServer`, platform services, and a prefixed `HttpClient`
- `HttpServer.layerTestClient` wraps any `HttpServer` and `HttpClient` (mapping unspecified hosts to IPv4 loopback; dies on Unix sockets)
- `NodeHttpServer.layerServer(createServer, options)` binds `HttpServer` alone for address-derived config; redial tests rebind its port:

```ts
const listening = Context.get(yield* Layer.build(layerServer(createServer, { host: '127.0.0.1', port: 0 })), HttpServer.HttpServer);
const url = yield* Match.valueTags(listening.address, { UnixPathAddress: Effect.die, InetAddressV4: served, InetAddressV6: served });
const handler = yield* HttpRouter.toHttpEffect((yield* hosted(new URL(url).host)).layer);
yield* Effect.provideService(Layer.build(HttpServer.serve(handler)), HttpServer.HttpServer, listening);
```

`served` converts an address via `NetAddress.toUrl`, and `hosted` builds the server layer accepting that host.

## [03]-[ROUTED_FETCH]

`FetchHttpClient.layer` reads `FetchHttpClient.Fetch` (defaulting to `globalThis.fetch`, cached at first read):
- Provide `Layer.succeed(FetchHttpClient.Fetch, fetch)` to intercept requests without sockets
- `HttpEffect.toWebHandlerWith(context)` converts an `HttpServerRequest` handler into a `fetch` reading `context` services (`TestClock` advances work)
- `HttpRouter.toWebHandler(layer)` exposes an entire router as `fetch`; store its handler in a `MutableRef` to swap peer behavior mid-test
- Replay fixtures key cloned `Response` values by `<method> <url>`, returning 404 for unknown keys and recording requests for assertion
