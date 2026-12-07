---
name: transport
description: Use when building HTTP APIs, HTTP clients and servers, RPC endpoints, sockets, datagrams, DNS/network utilities, or GraphQL clients with Effect.
---

# [TYPESCRIPT_TRANSPORT]

Typed HTTP APIs, HTTP clients and servers, RPC protocols, raw sockets, datagrams, network primitives, and GraphQL clients in Effect.

Use `typescript:coding` for Effect and Schema patterns, `typescript:node` for `@effect/platform-node` servers and sockets, and `typescript:ui` for browser query and state bindings.

[REFERENCES]:
- [01]-[HTTP_API](references/http-api.md): `effect/http-api` contracts, parse options, security, ProblemDetails, OpenAPI
- [02]-[HTTP](references/http.md): `effect/http` clients, resilience pipelines, routers, middleware, static serving
- [03]-[RPC](references/rpc.md): `effect/rpc` groups, streams, middleware, serialization, transports, OpenRPC
- [04]-[SOCKETS](references/sockets.md): `effect/socket`, `SocketServer`, `DatagramSocket`, Workers WebSockets, `effect/net`
- [05]-[GRAPHQL](references/graphql.md): `effect/graphql` operations, pagination, subscriptions, resolvers, codegen

## [01]-[SELECTION]

| [INDEX] | [NEED]                                   | [FAMILY]          | [ENTRY]                                                          |
| :-----: | :--------------------------------------- | :---------------- | :--------------------------------------------------------------- |
|  [01]   | Public REST API, OpenAPI, typed clients  | `effect/http-api` | `HttpApi`, `HttpApiBuilder`, `HttpApiClient`, `OpenApi`          |
|  [02]   | Custom routes, proxies, webhooks, raw IO | `effect/http`     | `HttpClient`, `HttpRouter`, `HttpMiddleware`, `HttpStaticServer` |
|  [03]   | Effect-to-Effect calls, streams, workers | `effect/rpc`      | `Rpc`, `RpcGroup`, `RpcServer`, `RpcClient`, `RpcWorker`         |
|  [04]   | Raw WebSockets, TCP/TLS/Unix, UDP        | `effect/socket`   | `Socket`, `SocketServer`, `DatagramSocket`                       |
|  [05]   | IP addresses, CIDR ranges, DNS           | `effect/net`      | `NetAddress`, `IpNetwork`, `Host`, `Dns`, `AddressResolver`      |
|  [06]   | GraphQL ops, subscriptions, batching     | `effect/graphql`  | `GraphQL`, `GraphQLClient`, `GraphQLProtocol`, `GraphQLResolver` |

## [02]-[BOUNDARY_SEQUENCE]

- Declare module-level wire contracts and error schemas before choosing a server or client transport
- Select the transport protocol and framing codec that matches peer requirements and streaming semantics
- Layer client timeout, retry, rate-limit, and circuit-breaker policies once at service construction rather than per call
- Bind host adapters (`@effect/platform-node/*`, `FetchHttpClient`, `HttpRouter.toWebHandler`) strictly at entry points
