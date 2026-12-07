# [TRANSPORT_RPC]

Typed RPC procedures, streaming responses, middleware, framing codecs, transports, and OpenRPC specs in `effect/rpc`.

## [01]-[CONTRACT_AND_SERVER]

- Declare procedures with `Rpc.make(tag, { payload, success, error, stream })` or `Rpc.custom`, and aggregate them with `RpcGroup.make`
- Mark streamed response schemas with `stream: true` on `Rpc.make` or `RpcSchema.Stream(success, error)`; detect aborts via `RpcSchema.ClientAbort`
- Configure execution via `Rpc.ParseOptions`, `Rpc.TracingEnabled` (`'both' | 'client' | 'none' | 'server'`), `Rpc.fork`, `Rpc.uninterruptible`
- Extract individual procedure types by tag with `Rpc.ByTag<Rpcs, 'Tag'>`
- Bind handlers via `RpcServer.toLayer(Group, handlers)` and configure `{ concurrency, disableFatalDefects, spanPrefix }` on `RpcServer.layer`
- Pick a server protocol: `layerProtocolHttp`, `layerProtocolSocket`, `layerProtocolWebsocket`, `layerProtocolWorkerRunner`, or `toHttpEffect`

```ts
import { Schema } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';

class Item extends Schema.Class<Item, { readonly brand: unique symbol }>('Item')({
    id: Schema.String,
    name: Schema.String,
}) {}

class ItemNotFound extends Schema.TaggedError<ItemNotFound, { readonly brand: unique symbol }>('ItemNotFound')('ItemNotFound', {
    id: Schema.String,
}) {}

class ItemRpcs extends RpcGroup.make(
    Rpc.make('FindItem', {
        payload: { id: Schema.String },
        success: Item,
        error: ItemNotFound,
    }),
    Rpc.make('WatchItems', {
        success: Item,
        error: ItemNotFound,
        stream: true,
    }),
) {}

export { ItemRpcs };
```

## [02]-[CLIENT_AND_MIDDLEWARE]

- Build clients with `RpcClient.make(Group)` or `makeNoSerialization` for in-process bridges; pass `{ flatten: true }` for flat results
- Propagate per-call metadata through `RpcClient.withHeaders` and `RpcClient.CurrentHeaders`
- Observe sockets via `RpcClient.ConnectionHooks`, reconnect via `retryPolicy`, and configure heartbeats via `pingInterval`
- Declare authentication and tenant context via `RpcMiddleware.Service`
- Implement client-side outgoing middleware via `RpcMiddleware.layerClient(AuthMiddleware, impl)` to attach credentials on every call

## [03]-[SERIALIZATION_AND_TRANSPORTS]

| [INDEX] | [LAYER]                              | [FRAMING_AND_NOTES]                                                               |
| :-----: | :----------------------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | `RpcSerialization.layerJson`         | Single-message JSON for pre-framed transports (WebSocket, HTTP, workers)          |
|  [02]   | `RpcSerialization.layerNdjson`       | Newline-delimited JSON for stream transports (TCP, Unix sockets, stdio pipes)     |
|  [03]   | `RpcSerialization.layerNdjsonWith`   | NDJSON with configurable `maxBufferSize` (`number` or `'unbounded'`)              |
|  [04]   | `RpcSerialization.layerJsonRpc`      | JSON-RPC 2.0; pass `{ controlMessages: false, strict: true }` for external peers  |
|  [05]   | `RpcSerialization.layerNdJsonRpc`    | Newline-delimited JSON-RPC 2.0; streaming RPCs unsupported in `strict: true` mode |
|  [06]   | `RpcSerialization.layerSchemaBinary` | Binary `SchemaBinary` envelopes (16 MiB default `maxFrameSize`)                   |

- Check `serialization.supportsControlMessages !== false` before enabling protocol ping frames, since `strict: true` JSON-RPC rejects control frames
- Transports cover HTTP batch (`layerProtocolHttp`), WebSockets (`layerProtocolSocket`), TCP/TLS, Unix sockets, and stdio pipes
- Run worker RPC bridges through `RpcWorker` with `RpcClient.layerProtocolWorker` and `RpcServer.layerProtocolWorkerRunner`
- Dial outbound from a server behind NAT by supplying a client `Socket` into `RpcServer.layerProtocolSocket` instead of a listening `SocketServer`
- Generate OpenRPC 1.x specifications directly from any `RpcGroup` via `OpenRpc.fromGroup(Group)`
