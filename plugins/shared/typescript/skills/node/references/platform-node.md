# [EFFECT_PLATFORM_NODE]

Layers of `@effect/platform-node` back Effect services with Node.

## [01]-[SUBPATH_DISCIPLINE]

Each module imports by subpath and exports flat names (`layer`, `make`, `runMain`):
- `@effect/platform-node` as a root evaluates every service on import, and leaves out `Undici`

## [02]-[RUNTIME_AND_SERVICES]

`NodeServices` covers most programs, and the modules it joins also stand alone:

| [INDEX] | [SUBPATH]                 | [EXPORTS]                              | [NOTES]                                                          |
| :-----: | :------------------------ | :------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `NodeRuntime`             | `runMain`                              | Entry-point runner handling SIGINT, SIGTERM, and exit codes      |
|  [02]   | `NodeServices`            | `layer`                                | `ChildProcessSpawner`, `FileSystem`, `Path`, `Stdio`, `Terminal` |
|  [03]   | `NodeFileSystem`          | `layer`                                | `FileSystem` service backed by `node:fs`                         |
|  [04]   | `NodePath`                | `layer`, `layerPosix`, `layerWin32`    | `Path` service backed by `node:path`                             |
|  [05]   | `NodeStdio`               | `layer`                                | `Stdio` service over `process.stdin`, `stdout`, and `stderr`     |
|  [06]   | `NodeTerminal`            | `layer`, `make`                        | `Terminal` TTY service with custom `shouldQuit` predicate        |
|  [07]   | `NodeChildProcessSpawner` | `layer`, `layerProxyProcess`           | `ChildProcessSpawner` backed by `node:child_process`             |
|  [08]   | `NodeChildProcessProxy`   | `run`                                  | Child-side IPC proxy paired with `layerProxyProcess`             |
|  [09]   | `NodeCrypto`              | `layer`, `layerSecureRandom`, `layer*` | `SecureRandom`, `Digest`, `Mac`, `Kdf`, `Aead`, `Cipher`         |

- `NodeServices.layer` leaves out crypto, HTTP, sockets, DNS, and Redis, and each joins by its own layer
- `NodeCrypto.layerSecureRandom` joins a family layer (`layerMac`, `layerAead`) when code also draws random bytes itself

## [03]-[HTTP]

Clients choose an engine, and servers take a Node `createServer`:

| [INDEX] | [SUBPATH]                 | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :------------------------ | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeHttpClient`          | `layerUndici`, `layerUndiciOptions`, `layerDispatcher`     | No default `layer`; `dispatcherLayerGlobal`  |
|  [02]   | `NodeHttpClient`          | `layerNodeHttp`, `layerNodeHttpOptions`, `layerAgent`      | `node:http`; `Agent.keepAlive` defaults off  |
|  [03]   | `Undici`                  | Direct `undici` re-export                                  | Subpath-only (excluded from root barrel)     |
|  [04]   | `NodeHttpServer`          | `layer`, `layerConfig`, `layerServer`, `layerHttpServices` | Includes `layerTest`; HTTP/1.1 and HTTP/2    |
|  [05]   | `NodeHttpServer`          | `make`, `makeHandler`, `makeUpgradeHandler`                | Server and WebSocket upgrade constructors    |
|  [06]   | `NodeHttpPlatform`        | `layer`, `make`                                            | File streaming and platform HTTP helpers     |
|  [07]   | `NodeHttpServerRequest`   | `toIncomingMessage`, `toServerResponse`                    | Unwraps Node request/response at boundary    |
|  [08]   | `NodeHttpIncomingMessage` | `NodeHttpIncomingMessage`                                  | Base adapter for incoming HTTP messages      |
|  [09]   | `NodeMultipart`           | Stream/persisted multipart helpers                         | Multipart body parsing on Node               |
|  [10]   | `NodeMultipartParser`     | `make`, `MultipartStream`, `FileStream`                    | Streaming multipart parser over Node streams |

- `layerUndiciOptions({ connect: { socketPath, ca, cert, key } })` covers Unix sockets, private CAs, and mTLS
- `layerNodeHttpOptions` serves a peer that needs `http.Agent`, with `keepAlive: true` to reuse connections
- `http2.createSecureServer` takes `allowHTTP1: true` to accept WebSocket upgrades
- `gracefulShutdownTimeout` bounds the wait for open connections at shutdown, and `disablePreemptiveShutdown` skips the wait
- `websocket.highWaterMark` bounds bytes waiting on one inbound socket
- Streaming uploads outlive `createServer` defaults, so their server sets `requestTimeout: 0`

## [04]-[SOCKETS_STREAMS_NET_WORKERS]

Network, stream, and worker modules pair with one Effect service each:

| [INDEX] | [SUBPATH]             | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :-------------------- | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeSocket`          | `layerNet`, `layerTls`, `layerWebSocket*`, `fromDuplex`    | TCP, TLS, Unix, WebSocket (`chunkSize` 4096) |
|  [02]   | `NodeWS`              | `layerWebSocketConstructor`                                | `ws`-backed constructor for backpressure/TLS |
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
