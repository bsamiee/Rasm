# [TRANSPORT_SOCKETS_AND_NET]

Bidirectional byte and text sockets, socket servers, Cloudflare Workers WebSocket bridges, UDP datagrams, and `effect/net` primitives.

## [01]-[SOCKET_AND_SERVER]

- Drive `Socket` from `effect/socket` via `reader`, `readerBytes`, `readerString`, `writer`, `toChannel`, `toChannelString`, `toStream`, `makeChannel`
- Construct sockets from native handles via `Socket.makeWebSocket`, `Socket.fromWebSocket`, or `Socket.fromTransformStream`
- Upgrade plain sockets to TLS in place via `Socket.Reader.upgrade(options)`; missing credentials or unsupported hosts fail with `SocketUpgradeError`
- Inspect termination codes with `Socket.CloseEvent` and handle failures through `Socket.SocketError`
- Use `NodeSocket.makeTls`/`layerTls` and `NodeSocketServer.layerTls` for TLS, and `NodeSocket.fromDuplex(..., { chunkSize })` (default `4096`)
- Provide `NodeWS.layerWebSocketConstructor` when WebSocket read backpressure, custom `Host` headers, or per-message compression is required

## [02]-[FETCH_AND_WORKERS_WEBSOCKETS]

- `HttpServerRequest.fromWeb(request).upgrade` fails with `Not an upgradeable ServerRequest` on Fetch runtimes and Cloudflare Workers
- Intercept `Upgrade: websocket` before `HttpRouter.toWebHandler`, create `new WebSocketPair()`, and call `server.accept()`
- Bridge the accepted server socket with `Socket.fromWebSocket(Effect.succeed(server), { disableReconnects: true })` and return status `101`
- Register the scoped session promise with `context.waitUntil` and log failures with `Effect.catchCause` instead of fire-and-forget forks
- On Durable Objects, accept Hibernatable WebSockets via `context.acceptWebSocket(server)` and handle `webSocketMessage` and `webSocketClose`

```ts
import { Boolean, Effect } from 'effect';
import { Socket } from 'effect/socket';

const isWebSocketUpgrade = (request: Request): boolean => request.headers.get('upgrade')?.toLowerCase() === 'websocket';

const handleFetch = (
    request: Request,
    context: ExecutionContext,
    httpHandler: (request: Request) => Promise<Response>,
    onSocket: (socket: Socket.Socket) => Effect.Effect<void>,
): Promise<Response> =>
    Boolean.match(isWebSocketUpgrade(request), {
        onFalse: () => httpHandler(request),
        onTrue: () => {
            const { 0: client, 1: server } = new WebSocketPair();
            server.accept();
            context.waitUntil(
                Effect.runPromise(
                    Socket.fromWebSocket(Effect.succeed(server), { disableReconnects: true }).pipe(
                        Effect.flatMap(onSocket),
                        Effect.scoped,
                        Effect.catchCause((cause) => Effect.logError('WebSocket session failed', cause)),
                    ),
                ),
            );
            return Promise.resolve(new Response(null, { status: 101, webSocket: client }));
        },
    });

export { handleFetch };
```

## [03]-[DATAGRAM_SOCKETS]

- Open UDPv4 or UDPv6 endpoints with `DatagramSocket` from `effect/socket` (`make`, `makeFromBackingSocket`), backed by `NodeDatagramSocket.layer`
- Exchange packets through `Reader` and `Writer` interfaces with `Datagram` / `OutgoingDatagram` values and bounded `ReceiveBufferOptions`
- Match `DatagramSocketErrorReason` across `DatagramSocketOpenError`, `DatagramSocketReadError`, `DatagramSocketWriteError`
- Handle lifecycle and host failures via `DatagramSocketClosedError` and `DatagramSocketUnsupportedError`
- Narrow OS error details via `IoErrorKind`: `'MessageTooLarge'`, `'Unreachable'`, `'ConnectionRefused'`, `'PermissionDenied'`, or `'Unknown'`

## [04]-[NET_PRIMITIVES]

| [INDEX] | [MODULE]          | [CAPABILITY]                                                                         |
| :-----: | :---------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `NetAddress`      | Typed IPv4, IPv6, and `InetAddress` (IP and port) parsing, validation, formatting    |
|  [02]   | `IpNetwork`       | CIDR prefix parsing, containment (`contains`), and `trustedProxies` matching         |
|  [03]   | `IpInterface`     | Host IP paired with its network prefix length                                        |
|  [04]   | `Host`            | Validated `DomainName` and `IpAddress` host union                                    |
|  [05]   | `Dns`             | `A`, `AAAA`, `CAA`, `CNAME`, `MX`, `NAPTR`, `NS`, `PTR`, `SOA`, `SRV`, `TLSA`, `TXT` |
|  [06]   | `AddressResolver` | Hostname-to-IP address resolution backed by `NodeAddressResolver.layer` on Node      |
