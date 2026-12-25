# [TRANSPORT_RPC]

Effect programs call each other through one `RpcGroup`, over any transport.

## [01]-[CONTRACT_AND_SERVER]

Groups declare procedures, handlers become a layer, and the client is a service of its own:

```ts
import { Context, Effect, Layer, Schema, Stream } from 'effect';
import { Rpc, RpcClient, RpcGroup, RpcSerialization, RpcServer, RpcTest } from 'effect/rpc';

const Item = Schema.Struct({ id: Schema.String, name: Schema.NonEmptyString });

class ItemNotFound extends Schema.TaggedError<ItemNotFound>()('ItemNotFound', { id: Schema.String }) {}

class ItemRpcs extends RpcGroup.make(
    Rpc.make('FindItem', { payload: { id: Schema.String }, success: Item, error: ItemNotFound }),
    Rpc.make('WatchItems', { success: Item, stream: true }),
) {}

const ItemsLive = ItemRpcs.toLayer({
    FindItem: ({ id }) => Effect.fail(new ItemNotFound({ id })),
    WatchItems: () => Stream.make({ id: 'a', name: 'A' }),
});

const ItemRoutes = RpcServer.layerHttp({ group: ItemRpcs, path: '/rpc', protocol: 'http' }).pipe(
    Layer.provide([ItemsLive, RpcSerialization.layerNdjson]),
);

class Items extends Context.Service<Items>()('@app/Items', { make: RpcClient.make(ItemRpcs) }) {
    static readonly layer = (url: string) =>
        Layer.effect(this, this.make).pipe(Layer.provide(RpcClient.layerProtocolHttp({ url })), Layer.provide(RpcSerialization.layerNdjson));
    static readonly layerHandlers = Layer.effect(this, RpcTest.makeClient(ItemRpcs));
}
```

- `RpcTest.makeClient` answers the same client from `ItemsLive` in one process, its values passing no codec
- `layerHttp` serves a WebSocket for `RpcClient.layerProtocolSocket` unless `protocol` is `http`
- `RpcServer.layerHandlersHttp` in place of `toLayer` lets handlers read `HttpServerRequest`, which over a WebSocket is the request that opened it
- `RpcServer.layer(group)` serves over any protocol layer (`layerProtocolSocketServer`, `layerProtocolStdio`, `layerProtocolWorkerRunner`)
- `disableFatalDefects: true` returns a defect to its caller and keeps the connection open
- `Rpc.fork` runs a handler past the server's `concurrency`, and `Rpc.uninterruptible` finishes it once its caller leaves
- `RpcSchema.ClientAbort` marks an interruption that came from the caller
- `Rpc.ExtractTag<Rpcs, 'Tag'>` types code that handles one procedure

## [02]-[CLIENT_AND_MIDDLEWARE]

Middleware declares what it provides on the server and what the client sends:

```ts
import { Context, Effect, Layer, Schema } from 'effect';
import { Headers } from 'effect/http';
import { RpcMiddleware } from 'effect/rpc';

class Tenant extends Context.Service<Tenant, { readonly id: string }>()('@app/Tenant') {}

class TenantMissing extends Schema.TaggedError<TenantMissing>()('TenantMissing', {}) {}

class Tenancy extends RpcMiddleware.Service<Tenancy, { provides: Tenant }>()('@app/Tenancy', {
    error: TenantMissing,
    requiredForClient: true,
}) {
    static readonly layer = Layer.succeed(this, (handled, { headers }) =>
        Effect.provideServiceEffect(
            handled,
            Tenant,
            Effect.mapBoth(Effect.fromOption(Headers.get(headers, 'x-tenant')), {
                onFailure: () => new TenantMissing(),
                onSuccess: (id) => ({ id }),
            }),
        ),
    );
    static readonly layerClient = (id: string) =>
        RpcMiddleware.layerClient(this, ({ next, request }) => next({ ...request, headers: Headers.set(request.headers, 'x-tenant', id) }));
}
```

- `group.middleware(Tenancy)` covers the procedures above it
- `RpcClient.withHeaders` sets headers for one call, and `{ flatten: true }` makes the client one function over tags
- `RpcClient.ConnectionHooks` observes a socket that opens or closes, and `retryPolicy` decides its reconnects

## [03]-[SERIALIZATION_AND_TRANSPORTS]

Both ends provide the serialization their transport needs:

| [INDEX] | [LAYER]                              | [FRAMING]                                                        |
| :-----: | :----------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `RpcSerialization.layerJson`         | Whole messages over WebSocket, HTTP, or a worker                 |
|  [02]   | `RpcSerialization.layerNdjson`       | Lines over HTTP streams, TCP, Unix sockets, and standard streams |
|  [03]   | `RpcSerialization.layerNdjsonWith`   | Lines with `maxBufferSize` as their longest                      |
|  [04]   | `RpcSerialization.layerJsonRpc`      | JSON-RPC 2.0, `{ strict: true }` for a peer outside Effect       |
|  [05]   | `RpcSerialization.layerNdJsonRpc`    | JSON-RPC 2.0 by line, without streams when strict                |
|  [06]   | `RpcSerialization.layerSchemaBinary` | Binary frames with `maxFrameSize` as their largest               |

- Workers structure-clone values, so `RpcClient.layerProtocolWorker` takes no serialization
- Services behind NAT dial out, and a `SocketServer` over that client `Socket` serves calls back through it
- `OpenRpc.fromRpcGroup(Group, { info: { title, version } })` writes an OpenRPC document
