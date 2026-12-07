# [EFFECT_PLATFORM_NODE]

`@effect/platform-node/*` subpath modules, import discipline, service composition, and transport adapters.

## [01]-[SUBPATH_DISCIPLINE]

- Every `@effect/platform-node/<Module>` exports flat identifiers (`layer`, `make`, `runMain`), never a self-named namespace object
- Root barrel `@effect/platform-node` omits `Undici` and eagerly evaluates every service under unbundled Node ESM
- Import every module via subpath namespace import (`import * as NodeFileSystem from '@effect/platform-node/NodeFileSystem'`)
- Never import from the root `@effect/platform-node` barrel and never alias flat exports (`import { layer as fsLayer }`)

## [02]-[RUNTIME_AND_SERVICES]

| [INDEX] | [SUBPATH]                 | [EXPORTS]         | [NOTES]                                                                  |
| :-----: | :------------------------ | :---------------- | :----------------------------------------------------------------------- |
|  [01]   | `NodeRuntime`             | `runMain`         | Entry-point runner handling SIGINT, SIGTERM, and exit codes              |
|  [02]   | `NodeServices`            | `layer`           | Bundles `ChildProcessSpawner`, `FileSystem`, `Path`, `Stdio`, `Terminal` |
|  [03]   | `NodeFileSystem`          | `layer`           | `FileSystem` service backed by `node:fs`                                 |
|  [04]   | `NodePath`                | `layer`           | `Path` service backed by `node:path`                                     |
|  [05]   | `NodeStdio`               | `layer`           | `Stdio` service over `process.stdin`, `stdout`, and `stderr`             |
|  [06]   | `NodeTerminal`            | `layer`, `make`   | `Terminal` TTY service with custom `shouldQuit` predicate                |
|  [07]   | `NodeChildProcessSpawner` | `layer`           | `ChildProcessSpawner` backed by `node:child_process`                     |
|  [08]   | `NodeChildProcessProxy`   | Proxy IPC helpers | Bridges child-process stdio and IPC channels                             |
|  [09]   | `NodeCrypto`              | `layer`, `layer*` | `SecureRandom`, `Digest`, `Mac`, `Kdf`, `Aead`, `Cipher`, `Signature`    |

- `NodeCrypto.layer` supplies all crypto families including `KeyAgreement` and `KeyWrap`
- Per-family crypto layers (`layerDigest`, `layerMac`, `layerKdf`, `layerAead`) each supply `SecureRandom`
- `NodeServices.layer` omits `NodeCrypto`, `NodeHttpClient`, `NodeHttpServer`, `NodeSocket`, `NodeDns`, `NodeDatagramSocket`, and `NodeRedis`
- Provide each excluded service layer explicitly at the entry point when required

## [03]-[HTTP]

| [INDEX] | [SUBPATH]                 | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :------------------------ | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeHttpClient`          | `layerUndici`, `layerUndiciOptions`, `layerDispatcher`     | No default `layer`; includes `UndiciOptions` |
|  [02]   | `NodeHttpClient`          | `layerNodeHttp`, `layerNodeHttpOptions`, `layerAgent`      | `node:http`; `Agent.keepAlive` defaults off  |
|  [03]   | `Undici`                  | Direct `undici` re-export                                  | Subpath-only (excluded from root barrel)     |
|  [04]   | `NodeHttpServer`          | `layer`, `layerConfig`, `layerServer`, `layerHttpServices` | Includes `layerTest`; HTTP/1.1 and HTTP/2    |
|  [05]   | `NodeHttpServer`          | `make`, `makeHandler`, `makeUpgradeHandler`                | Server and WebSocket upgrade constructors    |
|  [06]   | `NodeHttpPlatform`        | `layer`, `make`                                            | File streaming and platform HTTP helpers     |
|  [07]   | `NodeHttpServerRequest`   | `toIncomingMessage`, `toServerResponse`                    | Unwraps Node request/response at boundary    |
|  [08]   | `NodeHttpIncomingMessage` | `NodeHttpIncomingMessage`                                  | Base adapter for incoming HTTP messages      |
|  [09]   | `NodeMultipart`           | Stream/persisted multipart helpers                         | Multipart body parsing on Node               |
|  [10]   | `NodeMultipartParser`     | `make`, `MultipartStream`, `FileStream`                    | Streaming multipart parser over Node streams |

- Pass `layerUndici` for standard outbound HTTP; use `layerNodeHttpOptions({ keepAlive: true })` when a peer requires `http.Agent` TLS behavior

## [04]-[SOCKETS_STREAMS_NET_WORKERS]

| [INDEX] | [SUBPATH]             | [EXPORTS]                                                  | [NOTES]                                      |
| :-----: | :-------------------- | :--------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `NodeSocket`          | `layerNet`, `layerTls`, `layerWebSocket*`                  | TCP, TLS, Unix, and WebSocket client sockets |
|  [02]   | `NodeWS`              | `layerWebSocketConstructor`                                | `ws`-backed constructor for custom TLS       |
|  [03]   | `NodeSocketServer`    | `layer`, `layerTls`, `layerWebSocket`, `make`              | TCP, TLS, Unix, and WebSocket socket servers |
|  [04]   | `NodeDatagramSocket`  | `layer`, `make`                                            | UDPv4 / UDPv6 via `node:dgram`               |
|  [05]   | `NodeDns`             | `layer`                                                    | `Dns` resolver via `node:dns/promises`       |
|  [06]   | `NodeAddressResolver` | `layer`                                                    | `AddressResolver` via OS DNS lookup          |
|  [07]   | `NodeStream`          | `fromReadable`, `toReadable`, `fromDuplex`, `pipeThrough*` | Bridge between `Stream` and Node streams     |
|  [08]   | `NodeSink`            | `fromWritable`, `fromWritableChannel`, `pullIntoWritable`  | Converts Node `Writable` to Effect `Sink`    |
|  [09]   | `NodeWorker`          | `layer`, `layerPlatform`                                   | Spawns `worker_threads` or forked children   |
|  [10]   | `NodeWorkerRunner`    | `layer`                                                    | Worker-side runner for `effect/workers`      |
|  [11]   | `NodeClusterHttp`     | `layer`, `layerHttpServer`                                 | Effect Cluster transport over Node HTTP      |
|  [12]   | `NodeClusterSocket`   | `layer`, `layerDispatcherK8s`, `layerK8sHttpClient`        | Cluster socket transport and K8s HTTP client |
|  [13]   | `NodeRedis`           | `layer`, `layerConfig`, `NodeRedis`                        | Redis client layer backed by `redis` peer    |

```ts
import * as NodeCrypto from '@effect/platform-node/NodeCrypto';
import * as NodeHttpClient from '@effect/platform-node/NodeHttpClient';
import * as NodeHttpServer from '@effect/platform-node/NodeHttpServer';
import * as NodeRuntime from '@effect/platform-node/NodeRuntime';
import * as NodeServices from '@effect/platform-node/NodeServices';
import { Effect, Layer } from 'effect';
import { createServer } from 'node:http';

const ServerLive = Layer.mergeAll(
    NodeServices.layer,
    NodeCrypto.layer,
    NodeHttpClient.layerUndici,
    NodeHttpServer.layer(createServer, { port: 3000 }),
);

const main = Effect.never.pipe(Effect.provide(ServerLive));

NodeRuntime.runMain(main);
```
