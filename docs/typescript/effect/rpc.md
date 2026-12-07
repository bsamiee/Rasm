# [EFFECT_RPC]

Typed RPC procedures, streaming serialization, NDJSON patch, and bidirectional sockets over `effect/rpc` and `effect/socket` 4.2.1.

## [01]-[RPC_MODULES]

`effect/rpc` exports 13 modules for schema-validated request/response and streaming RPC across HTTP, WebSockets, and Workers:

| [INDEX] | [MODULE]           | [ROLE]                                                                                                             |
| :-----: | :----------------- | :----------------------------------------------------------------------------------------------------------------- |
|  [01]   | `Rpc`              | Declares single typed procedure (`Rpc.make`) with payload, success, error, and stream schema                       |
|  [02]   | `RpcGroup`         | Aggregates `Rpc` procedures with shared prefix, middleware, and handler derivation                                 |
|  [03]   | `RpcSchema`        | Streaming response wrapper (`RpcSchema.Stream`) and RPC-specific schema annotations                                |
|  [04]   | `RpcMessage`       | Wire envelope schemas (`Request`, `Exit`, `Chunk`, `Interrupt`, `Ack`, `Pong`)                                     |
|  [05]   | `RpcMiddleware`    | Typed client and server middleware injecting request context or enforcing auth                                     |
|  [06]   | `RpcSerialization` | Wire codecs (`layerJson`, `layerNdjson`, `layerNdjsonWith`, `layerJsonRpc`, `layerNdJsonRpc`, `layerSchemaBinary`) |
|  [07]   | `RpcServer`        | Serves `RpcGroup` handlers over HTTP (`layerProtocolHttp`), WebSocket (`layerProtocolSocket`), or worker           |
|  [08]   | `RpcClient`        | Typed client (`make`, `layerProtocolHttp`, `layerProtocolSocket`, `layerProtocolWorker`)                           |
|  [09]   | `RpcClientError`   | Client transport, protocol, and decode error types                                                                 |
|  [10]   | `RpcWorker`        | Worker protocol transport integrating `effect/workers` with `RpcClient` and `RpcServer`                            |
|  [11]   | `RpcTest`          | In-memory client/server test harness executing handlers without network I/O                                        |
|  [12]   | `OpenRpc`          | Generates OpenRPC discovery documents from `RpcGroup` definitions                                                  |
|  [13]   | `Utils`            | Shared framing and handler helper utilities                                                                        |

`RpcSerialization` codecs and Rasm patch:
- `layerJson` encodes single JSON arrays; `layerNdjson` and `layerNdjsonWith(StreamOptions)` frame streaming chunks over newline-delimited JSON
- `layerJsonRpc` and `layerNdJsonRpc` speak JSON-RPC 2.0 (used by `effect/ai` `McpServer` over HTTP and stdio)
- `layerSchemaBinary` encodes binary frames via `effect/encoding` `SchemaBinary`
- `MaxBufferSizeExceeded`, `NdjsonDecodeError`, and `JsonRpcDecodeError` bound frame sizes and report parse failures
- `.config/patches/effect@4.2.1.patch` patches `RpcSerialization.makeNdjson` so `decode` scans each incoming chunk once

## [02]-[SOCKETS]

`effect/socket` exports 3 modules covering stream sockets, servers, and UDP datagrams:

| [INDEX] | [MODULE]         | [ROLE]                                                                                  |
| :-----: | :--------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | `Socket`         | Bidirectional socket (`make`, `readerBytes`, `readerString`, `WebSocketConstructor`)    |
|  [02]   | `SocketServer`   | Scoped listening server accepting `Socket` connections (`SocketServerError`, `Address`) |
|  [03]   | `DatagramSocket` | UDP datagram socket (`makeFromBackingSocket`, `DatagramSocketError` with 5 reasons)     |

Socket lifecycle rules:
- `Socket.readerBytes` and `Socket.readerString` return scoped chunk pullers yielding `NonEmptyReadonlyArray` batches
- `Socket.WebSocketConstructor` decouples WebSocket consumers (`RpcClient`, `DevToolsHeadless.layerWebSocket`) from global `WebSocket`
- `Socket.CloseEvent` separates normal close codes from `SocketError` transport failures
- `DatagramSocket` models `Open`, `Read`, `Write`, `Closed`, and `Unsupported` reasons under `DatagramSocketError`
