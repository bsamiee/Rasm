# [EFFECT_PLATFORM_NODE]

Layers of `@effect/platform-node` back Effect services with Node.

## [01]-[SUBPATH_DISCIPLINE]

Each module imports by subpath and exports flat names (`layer`, `make`, `runMain`), as the `@effect/platform-node` root evaluates every service on import.

## [02]-[RUNTIME_AND_SERVICES]

`NodeServices` covers most programs, and each service it joins has its own `layer` (`NodeFileSystem`, `NodeStdio`, `NodeTerminal`):

| [INDEX] | [SUBPATH]                 | [EXPORTS]                              | [NOTES]                                                          |
| :-----: | :------------------------ | :------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `NodeRuntime`             | `runMain`                              | Entry-point runner handling SIGINT, SIGTERM, and exit codes      |
|  [02]   | `NodeServices`            | `layer`                                | `ChildProcessSpawner`, `FileSystem`, `Path`, `Stdio`, `Terminal` |
|  [03]   | `NodePath`                | `layer`, `layerPosix`, `layerWin32`    | Path rules of this host, POSIX, or Windows                       |
|  [04]   | `NodeTerminal`            | `layer`, `make`                        | `make(shouldQuit)` sets the keys that end a prompt               |
|  [05]   | `NodeChildProcessSpawner` | `layer`, `layerProxyProcess`           | Spawns here, or through a proxy process                          |
|  [06]   | `NodeChildProcessProxy`   | `run`                                  | Child side of `layerProxyProcess`                                |
|  [07]   | `NodeCrypto`              | `layer`, `layerSecureRandom`, `layer*` | `SecureRandom`, `Digest`, `Mac`, `Kdf`, `Aead`, `Cipher`         |

- `NodeServices.layer` leaves out crypto, HTTP, sockets, DNS, and Redis, and each joins by its own layer
- `NodeCrypto.layerSecureRandom` joins a family layer (`layerMac`, `layerAead`) when code also draws random bytes itself

## [03]-[HTTP]

Clients choose an engine, and servers take a Node `createServer`:

| [INDEX] | [SUBPATH]                 | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :------------------------ | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeHttpClient`          | `layerUndici`, `layerUndiciOptions`, `layerDispatcher`     | No default `layer`; `dispatcherLayerGlobal`  |
|  [02]   | `NodeHttpClient`          | `layerNodeHttp`, `layerNodeHttpOptions`, `layerAgent`      | `node:http` and `node:https` agents          |
|  [03]   | `Undici`                  | Direct `undici` re-export                                  | Absent from the package root                 |
|  [04]   | `NodeHttpServer`          | `layer`, `layerConfig`, `layerServer`, `layerHttpServices` | Includes `layerTest`; HTTP/1.1 and HTTP/2    |
|  [05]   | `NodeHttpServer`          | `make`, `makeHandler`, `makeUpgradeHandler`                | Server and WebSocket upgrade constructors    |
|  [06]   | `NodeHttpPlatform`        | `layer`, `make`                                            | File streaming and platform HTTP helpers     |
|  [07]   | `NodeHttpServerRequest`   | `toIncomingMessage`, `toServerResponse`                    | Unwraps Node request/response at boundary    |
|  [08]   | `NodeHttpIncomingMessage` | `NodeHttpIncomingMessage`                                  | Base adapter for incoming HTTP messages      |
|  [09]   | `NodeMultipart`           | `stream`, `persisted`, `fileToReadable`                    | `persisted` writes files to a scoped folder  |
|  [10]   | `NodeMultipartParser`     | `make`, `MultipartStream`, `FileStream`                    | Streaming multipart parser over Node streams |

- `layerUndiciOptions({ connect: { socketPath, ca, cert, key } })` covers Unix sockets, private CAs, and mTLS
- `layerNodeHttpOptions` serves a peer that needs `http.Agent`, with `keepAlive: true` to reuse connections
- `http2.createSecureServer` takes `allowHTTP1: true` to accept WebSocket upgrades
- `gracefulShutdownTimeout` bounds the wait for open connections at shutdown, and `disablePreemptiveShutdown` skips the wait
- `websocket.highWaterMark` bounds bytes waiting on one inbound socket, and `closeTimeout` (500 ms) the wait for its close frame at shutdown
- `createServer` answers `408` to a body still open after 5 minutes, so upload servers set `requestTimeout: 0`
- `requestTimeout: 0` drops the 60-second header deadline as well, which `headersTimeout: 60_000` restores

## [04]-[SOCKETS_STREAMS_NET_WORKERS]

Network, stream, and worker modules pair with one Effect service each:

| [INDEX] | [SUBPATH]             | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :-------------------- | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeSocket`          | `layerNet`, `layerTls`, `layerWebSocket*`, `fromDuplex`    | TCP, TLS, Unix, WebSocket (`chunkSize` 4096) |
|  [02]   | `NodeWS`              | `layerWebSocketConstructor`                                | `WebSocketConstructor` over the `ws` package |
|  [03]   | `NodeSocketServer`    | `layer`, `layerTls`, `layerWebSocket`, `make`              | TCP, TLS, Unix, and WebSocket socket servers |
|  [04]   | `NodeDatagramSocket`  | `layer`, `make`, `fromSocket`                              | UDPv4 / UDPv6 via `node:dgram`               |
|  [05]   | `NodeDns`             | `layer`, `layerConfig`, `make`                             | `Dns` resolver via `node:dns/promises`       |
|  [06]   | `NodeAddressResolver` | `layer`                                                    | `AddressResolver` via OS DNS lookup          |
|  [07]   | `NodeStream`          | `fromReadable`, `toReadable`, `fromDuplex`, `pipeThrough*` | Bridge between `Stream` and Node streams     |
|  [08]   | `NodeSink`            | `fromWritable`, `fromWritableChannel`, `pullIntoWritable`  | Converts Node `Writable` to Effect `Sink`    |
|  [09]   | `NodeWorker`          | `layer`, `layerPlatform`                                   | Spawns `worker_threads` or forked children   |
|  [10]   | `NodeWorkerRunner`    | `layer`                                                    | Worker-side runner for `effect/workers`      |
|  [11]   | `NodeClusterHttp`     | `layer`, `layerHttpServer`                                 | Effect Cluster transport over Node HTTP      |
|  [12]   | `NodeClusterSocket`   | `layer`, `layerDispatcherK8s`, `layerK8sHttpClient`        | Cluster socket transport and K8s HTTP client |
|  [13]   | `NodeRedis`           | `layer`, `layerConfig`, `NodeRedis`                        | Redis client layer backed by `redis` peer    |

Entry modules join the layers once and launch them:

```ts
import { createServer } from 'node:http';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { Config, Layer } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';

const Health = HttpRouter.add('GET', '/health', HttpServerResponse.empty());

HttpRouter.serve(Health).pipe(Layer.provide(layerConfig(createServer, { port: Config.Port('PORT') })), Layer.launch, runMain);
```
