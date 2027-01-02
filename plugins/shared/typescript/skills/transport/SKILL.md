---
name: transport
description: Use when building HTTP APIs, HTTP clients and servers, RPC endpoints, sockets, datagrams, DNS/network utilities, or GraphQL clients with Effect.
---

# [TYPESCRIPT_TRANSPORT]

Network contracts, clients, and servers in Effect.

Use `typescript:node` for Node servers and sockets, `typescript:typescript-ui` for browser queries, and `typescript:typescript-testing` for in-memory clients.

[REFERENCES]:
- [01]-[HTTP_API](references/http-api.md): `effect/http-api` contracts, parse options, security, ProblemDetails, OpenAPI
- [02]-[HTTP](references/http.md): `effect/http` clients, resilience pipelines, routers, middleware, static serving
- [03]-[RPC](references/rpc.md): `effect/rpc` groups, streams, middleware, serialization, transports, OpenRPC
- [04]-[SOCKETS](references/sockets.md): `effect/socket`, `SocketServer`, `DatagramSocket`, Workers WebSockets, `effect/net`
- [05]-[GRAPHQL](references/graphql.md): `effect/graphql` operations, pagination, subscriptions, resolvers, codegen

## [01]-[SELECTION]

Peers decide the family:

| [INDEX] | [NEED]                                   | [FAMILY]          | [ENTRY]                                                          |
| :-----: | :--------------------------------------- | :---------------- | :--------------------------------------------------------------- |
|  [01]   | Public REST API, OpenAPI, typed clients  | `effect/http-api` | `HttpApi`, `HttpApiBuilder`, `HttpApiClient`, `OpenApi`          |
|  [02]   | Custom routes, proxies, webhooks, raw IO | `effect/http`     | `HttpClient`, `HttpRouter`, `HttpMiddleware`, `HttpStaticServer` |
|  [03]   | Effect-to-Effect calls, streams, workers | `effect/rpc`      | `Rpc`, `RpcGroup`, `RpcServer`, `RpcClient`, `RpcWorker`         |
|  [04]   | Raw WebSockets, TCP/TLS/Unix, UDP        | `effect/socket`   | `Socket`, `SocketServer`, `DatagramSocket`                       |
|  [05]   | IP addresses, CIDR ranges, DNS           | `effect/net`      | `NetAddress`, `IpNetwork`, `Host`, `Dns`, `AddressResolver`      |
|  [06]   | GraphQL ops, subscriptions, batching     | `effect/graphql`  | `GraphQL`, `GraphQLClient`, `GraphQLProtocol`, `GraphQLResolver` |

## [02]-[BOUNDARY_SEQUENCE]

Work runs from contract to host:
1. Declare the contract and its error schemas in a module both sides import
2. Implement handlers against services, and derive clients, documentation, and test clients from the contract
3. Set timeout, retry, rate limit, and circuit breaker once, as the client service is built
4. Bind a host at the entry module (`@effect/platform-node/*`, `FetchHttpClient`, `HttpRouter.toWebHandler`)
