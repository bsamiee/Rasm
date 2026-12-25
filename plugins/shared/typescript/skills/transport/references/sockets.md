# [TRANSPORT_SOCKETS_AND_NET]

Bytes and text between peers, and the addresses that name them.

## [01]-[SOCKET_AND_SERVER]

`Socket` is one connection with a scoped `reader` and `writer`, and every transport returns that type:
- `Socket.toChannel` and `Socket.toStream` connect a socket to stream operators
- `Socket.makeWebSocket(url)` dials, and `fromWebSocket` and `fromTransformStream` wrap a handle a host already holds
- `reader.upgrade(options)` turns a plain connection into TLS in place, and fails with `SocketUpgradeError` where a host cannot
- `SocketCloseError` is the reason of `Socket.SocketError` that holds a peer's close code
- `NodeSocket.makeTls` and `NodeSocketServer.layerTls` open TLS from the first byte
- `NodeWS.layerWebSocketConstructor` adds read backpressure, a `Host` header, message compression, and the HTTP `status` of a refused upgrade
- `Socket.layerWebSocket` takes that constructor, and `NodeSocket.layerWebSocket` keeps Node's global `WebSocket` whatever is provided

## [02]-[FETCH_AND_WORKERS_WEBSOCKETS]

Workers and other Fetch hosts leave `request.upgrade` unsupported, so a handler bridges `WebSocketPair` itself:

```ts
import { Effect } from 'effect';
import { Socket } from 'effect/socket';

const upgraded = Effect.fnUntraced(function* (context: ExecutionContext, session: (socket: Socket.Socket) => Effect.Effect<void>) {
    const { 0: client, 1: server } = yield* Effect.sync(() => new WebSocketPair());
    yield* Effect.sync(() => server.accept());
    yield* Effect.sync(() =>
        context.waitUntil(
            Socket.fromWebSocket(
                Effect.acquireRelease(Effect.succeed(server), () => Effect.sync(() => server.close(1000))),
                { disableReconnects: true },
            ).pipe(
                Effect.flatMap(session),
                Effect.scoped,
                Effect.catchCause((cause) => Effect.logError('Session failed', cause)),
                Effect.runPromise,
            ),
        ),
    );
    return new Response(null, { status: 101, webSocket: client });
});
```

- `fetch` runs `upgraded` for a request with an `Upgrade: websocket` header, and sends every other to `HttpRouter.toWebHandler`
- `socket.writer` waits for an open `socket.reader`, so a session acquires its reader first
- `waitUntil` keeps the Worker alive until its session ends
- Durable Objects accept through `ctx.acceptWebSocket(server)` and read `webSocketMessage`, which lets an idle object hibernate

## [03]-[DATAGRAM_SOCKETS]

`DatagramSocket.make` binds a UDP endpoint over `NodeDatagramSocket.layer`:
- `Reader` and `Writer` exchange whole `Datagram` values, and `ReceiveBufferOptions` bounds what waits unread
- Failures name their step by reason (`DatagramSocketOpenError`, `DatagramSocketReadError`, `DatagramSocketWriteError`)
- `IoErrorKind` names what the OS refused (`MessageTooLarge`, `Unreachable`, `ConnectionRefused`, `PermissionDenied`)

## [04]-[NET_PRIMITIVES]

`effect/net` parses addresses once into values that compare and format:

| [INDEX] | [MODULE]          | [CAPABILITY]                                                                         |
| :-----: | :---------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `NetAddress`      | Typed IPv4, IPv6, and `InetAddress` (IP and port) parsing, validation, formatting    |
|  [02]   | `IpNetwork`       | CIDR prefix parsing, containment (`contains`), and `trustedProxies` matching         |
|  [03]   | `IpInterface`     | Host IP paired with its network prefix length                                        |
|  [04]   | `Host`            | Validated `DomainName` and `IpAddress` host union                                    |
|  [05]   | `Dns`             | `A`, `AAAA`, `CAA`, `CNAME`, `MX`, `NAPTR`, `NS`, `PTR`, `SOA`, `SRV`, `TLSA`, `TXT` |
|  [06]   | `AddressResolver` | Addresses the OS resolver returns for a host name                                    |
