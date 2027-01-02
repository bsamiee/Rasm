# [PEERS]

## [01]-[CONTRACT_CLIENTS]

Each family runs its own server and client in one process, and what that skips needs a server on port 0:

| [INDEX] | [FAMILY] | [CLIENT]                                   | [IMPORT]          | [MISSES]                           |
| :-----: | :------- | :----------------------------------------- | :---------------- | :--------------------------------- |
|  [01]   | HttpApi  | `HttpApiTest.groups(Api, ids)`             | `effect/http-api` | Sockets, aborts, body draining     |
|  [02]   | MCP      | `McpTest.makeClient(layer, { protocols })` | `effect/ai`       | HTTP, sessions, server requests    |
|  [03]   | RPC      | `RpcTest.makeClient(group, { flatten })`   | `effect/rpc`      | Codecs, server `concurrency`       |
|  [04]   | Cluster  | `Entity.makeTestClient(entity, layer)`     | `effect/cluster`  | Codecs, storage, sharding          |
|  [05]   | Cluster  | `TestRunner.layer`                         | `effect/cluster`  | Runner transport, restarts         |
|  [06]   | Workflow | `WorkflowEngine.layerMemory`               | `effect/workflow` | Process restart                    |
|  [07]   | GraphQL  | `GraphQLClient.makeTest`, `layerTest`      | `effect/graphql`  | Codecs, middleware, partial errors |
|  [08]   | Chat     | `ChatTest.layer(options)`, `conformance`   | `effect/chat`     | Live platform drift                |

[HTTP_API]:
- `HttpApiTest.groups(Api, ['<group>'])` calls named groups whose handlers sit in context, beside `HttpServer.layerServices`
- Endpoints of a group left unnamed die with `Unhandled endpoint`

[MCP]:
- `McpTest.makeClient` serves a layer of registrations over the protocol named first in `protocols`, or by `protocolVersion`
- Declared tool failures come back as a result with `isError: true`, so the call succeeds and its result holds the verdict
- Queue `client.notifications` holds server notifications in wire order, where a changed tool list is awaited
- Server requests to a client (sampling, elicitation) go through HTTP
- Session headers, protocol headers, and host checks take a JSON-RPC body posted to `HttpRouter.toWebHandler(layer)`

```ts
import { assert, it } from '@effect/vitest';
import { Effect } from 'effect';
import { McpProtocol, McpTest } from 'effect/ai';
import { OrderTools } from './order-tools.ts';

it.effect(
    'refuses a refund past what an order holds and leaves the order as it was',
    Effect.fnUntraced(function* () {
        const client = yield* McpTest.makeClient(OrderTools.layer({ a: 500 }), { protocols: [McpProtocol.v2025_11_25] });
        const refund = (cents: number) => client.callTool({ name: 'RefundOrder', arguments: { id: 'a', cents } });
        assert.isTrue((yield* refund(501)).isError);
        assert.deepStrictEqual((yield* refund(500)).structuredContent, { left: 0 });
    }),
);
```

[RPC]:
- `RpcTest.makeClient` runs acknowledgments, interrupts, headers, and middleware over values that never pass a codec
- `{ disableFatalDefects: true }` returns a handler defect as the exit of its call, as a server built with that option does

[CLUSTER]:
- `Entity.makeTestClient(entity, layer)` takes `ShardingConfig.layer()` and keeps the concurrency an entity declares
- `TestRunner.layer` runs `Sharding` over in-memory storage, and `MessageStorage.MemoryDriver` shows its `journal` and `requests`

[WORKFLOW]:
- `WorkflowEngine.layerMemory` replays a body and reuses exits of finished activities
- `DurableClock` sleeps end as `TestClock` advances
- Recovery after a restart takes `ClusterWorkflowEngine.layer` over a stored `MessageStorage`

[GRAPHQL]:
- `GraphQLClient.makeTest(group)(handlers)` returns a client value and `layerTest(Service, group)(handlers)` its layer, dying on a missing handler
- Operations keep their middleware in the type, so a test provides it

[CHAT]:
- `ChatTest.layer({ capabilities })` provides `Chat` over a fake platform, narrowed to the capabilities a test names
- `ChatTest` drives events (`userPosts`, `click`, `command`, `submit`), reads `calls`, and injects failures (`failNext`, `refuseFiles`)
- Stream age, interaction deadlines, and follow-up expiry move with `TestClock`
- `ChatTest.conformance(options)` registers the cases every adapter must pass

## [02]-[SERVERS]

Sockets, aborts, upgrades, and unread bodies need a listening server:
- `NodeHttpServer.layerTest` binds port 0 on loopback beside a client prefixed with its origin
- `HttpServer.layerTestClient` prefixes any `HttpClient` with the address of any `HttpServer` on a TCP port
- `layerServer(createServer, { port: 0 })` binds alone, so code reads the `address` of its `HttpServer` before it mounts an app
- Streams a test cuts midway end by closing the server's scope, which the client sees as a dropped connection

Code holding an absolute vendor origin meets its peer at `FetchHttpClient.Fetch`, where a router answers without a socket:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Layer } from 'effect';
import { FetchHttpClient, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { readRate } from './rates.ts';

const Vendor = HttpRouter.add(
    'GET',
    '/latest/:currency',
    Effect.map(HttpRouter.params, ({ currency }) =>
        currency === 'EUR' ? HttpServerResponse.jsonUnsafe({ rate: '1.0842' }) : HttpServerResponse.empty({ status: 422 }),
    ),
);
const routed = Layer.effect(
    FetchHttpClient.Fetch,
    Effect.map(
        Effect.acquireRelease(
            Effect.sync(() => HttpRouter.toWebHandler(Layer.provide(Vendor, HttpServer.layerServices), { disableLogger: true })),
            ({ dispose }) => Effect.promise(dispose),
        ),
        ({ handler }): typeof fetch =>
            (input, init) =>
                handler(new Request(input, init)),
    ),
);

it.effect(
    'names a currency its vendor lacks',
    Effect.fnUntraced(
        function* () {
            assert.strictEqual(yield* readRate('EUR'), 1.0842);
            assert.deepStrictEqual((yield* Effect.flip(readRate('XXX'))).reason, { _tag: 'UnknownCurrency', currency: 'XXX' });
        },
        Effect.provide(Layer.provide(FetchHttpClient.layer, routed)),
    ),
);
```

- `HttpEffect.toWebHandlerWith(context)` turns one handler into a `fetch` over the services of a test, its `TestClock` included
- Web handlers run uninterruptibly until they answer, so an aborted request stops a handler wrapped in `Effect.interruptible` alone
- Recorded peers key a cloned `Response` by method and URL, and an unknown key returns 404

## [03]-[CONTAINERS]

Engines without an in-process form run in a container, from a module package (`PostgreSqlContainer`), a published image (`GenericContainer`), or a suite's `Dockerfile` (`GenericContainer.fromDockerfile(dir).withBuildkit().build(name, options)`). Embedded engines (`PgliteClient.layer()`, SQLite at `:memory:`) serve code that embeds them, as one connection hides locks, isolation levels, and pool limits.

One container serves a file through an outer `layer`, and each test opens its own database through a `buildPerTest` layer inside it:

```ts
import { randomUUID } from 'node:crypto';
import { PgClient } from '@effect/sql-pg';
import { assert, layer } from '@effect/vitest';
import { PostgreSqlContainer } from '@testcontainers/postgresql';
import { Context, Effect, Layer, Redacted } from 'effect';
import { SqlClient } from 'effect/sql';
import { Bookings } from './bookings.ts';

class Postgres extends Context.Service<Postgres>()('test/Postgres', {
    make: Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(
            Effect.promise(() =>
                new PostgreSqlContainer('postgres:<tag>')
                    .withCommand(['postgres', '-c', 'fsync=off', '-c', 'full_page_writes=off'])
                    .withTmpFs({ '/var/lib/postgresql': 'rw' })
                    .start(),
            ),
        );
        const url = Redacted.make(container.getConnectionUri());
        return { url, admin: Context.get(yield* Layer.build(PgClient.layer({ url })), SqlClient.SqlClient) };
    }),
}) {}

const database = Layer.unwrap(
    Effect.gen(function* () {
        const { url, admin } = yield* Postgres;
        const name = yield* Effect.sync(() => randomUUID());
        yield* Effect.acquireRelease(admin`CREATE DATABASE ${admin(name)}`, () => Effect.orDie(admin`DROP DATABASE ${admin(name)} WITH (FORCE)`));
        return PgClient.layer({ url, database: name });
    }),
);

layer(Layer.effect(Postgres, Postgres.make), { excludeTestServices: true, concurrent: true })('postgres', (outer) =>
    outer.layer(Layer.provide(Bookings.layer, database), { buildPerTest: true })((it) => {
        it.effect(
            'refuses hours that overlap and takes hours that touch',
            Effect.fnUntraced(function* () {
                const bookings = yield* Bookings;
                yield* bookings.reserve({ room: 'a', from: 9, to: 11 });
                assert.strictEqual((yield* Effect.flip(bookings.reserve({ room: 'a', from: 10, to: 12 }))).reason._tag, 'Overlap');
                yield* bookings.reserve({ room: 'a', from: 11, to: 12 });
            }),
        );
    }),
);
```

`Bookings.layer` creates its table and exclusion constraint as it builds:
- Long migrations run once in a template database, which `CREATE DATABASE <name> TEMPLATE <template>` copies while no session holds it open
- Memory-backed data folders and disabled durability keep writes off disk
- Forced drops (`WITH (FORCE)`, ClickHouse `SYNC`) end connections a failed test left open
- Started containers are async disposables, so `Effect.acquireDisposable` stops them at scope close
- `container.exec(words)` returns `{ exitCode, output }`, and `withCopyContentToContainer` writes files before start
- `container.getHost()` and `container.getMappedPort(port)` give the address clients dial
- `{ deleteOnExit: false }` in `build` keeps an image built from a suite's `Dockerfile` for later runs

Readiness defaults to the image's health check, and to open ports for an image without one:
- Engines that restart while initializing open their port early, and take `Wait.forHealthCheck()` or `Wait.forLogMessage(text, <starts>)`
- Images without a shell never pass the port check, which runs inside the container, and take `Wait.forHttp(path, port)` or a log message
- UDP ports count as open at once, so a UDP service takes a log message or `Wait.forSuccessfulCommand(command)`, which runs in its shell
- `withStartupTimeout(ms)` bounds each wait, and `Wait.forAll([...])` joins strategies

Engines answer clients by address:
- Suites run on their engine's machine, where each query, mapped port, and bind mount resolves
- Testcontainers reads a `unix://`, `npipe://`, or `tcp://` `DOCKER_HOST` and refuses `ssh://`
- Engines in a virtual machine or on a remote host take `TESTCONTAINERS_HOST_OVERRIDE=<host>` unless published ports forward to loopback
- Sockets outside `/var/run/docker.sock` take `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock`, the path inside the engine's machine
