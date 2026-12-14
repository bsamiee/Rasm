# [ENVIRONMENTS]

## [01]-[CONTAINERS]

Services without an in-process form (PostgreSQL, ClickHouse, S3, SSH) run in a container:

| [INDEX] | [SOURCE]           | [FORM]                                                                     |
| :-----: | :----------------- | :------------------------------------------------------------------------- |
|  [01]   | Module package     | `new PostgreSqlContainer(image)`, `new ClickHouseContainer(image)`         |
|  [02]   | Published image    | `new GenericContainer(image)` with ports, environment, and a wait strategy |
|  [03]   | Suite `Dockerfile` | `GenericContainer.fromDockerfile(dir).withBuildkit().build(name, options)` |

One container serves a file through an outer `layer`, and each test opens its own database through a `buildPerTest` layer inside it:

```ts
import { randomUUID } from 'node:crypto';
import { PgClient } from '@effect/sql-pg';
import { assert, layer } from '@effect/vitest';
import { PostgreSqlContainer } from '@testcontainers/postgresql';
import { Context, Effect, Layer, Redacted } from 'effect';
import { SqlClient } from 'effect/sql';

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
    outer.layer(database, { buildPerTest: true })((it) => {
        it.effect(
            'starts empty',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                assert.deepStrictEqual(yield* sql`SELECT tablename FROM pg_tables WHERE schemaname = 'public'`, []);
            }),
        );
    }),
);
```

- Memory-backed data folders and disabled durability keep writes off disk
- Forced drops (`WITH (FORCE)`, ClickHouse `SYNC`) end connections a failed test left open
- `container.exec(words)` returns `{ exitCode, output }`, and `withCopyContentToContainer` writes files before start
- Started containers are async disposables, so `Effect.acquireDisposable` stops them at scope close

Wait strategies name the signal a service is ready on, within `withStartupTimeout(ms)`:

| [INDEX] | [STRATEGY]                           | [READY_WHEN]                                        |
| :-----: | :----------------------------------- | :-------------------------------------------------- |
|  [01]   | None set                             | Health check passes if present, else ports accept   |
|  [02]   | `Wait.forListeningPorts()`           | Every exposed port accepts on host and in container |
|  [03]   | `Wait.forHealthCheck()`              | Container reports healthy                           |
|  [04]   | `Wait.forHttp(path, port)`           | Path answers `response.ok` or `forStatusCode(code)` |
|  [05]   | `Wait.forLogMessage(text, n)`        | Log matches string or `RegExp` `n` times            |
|  [06]   | `Wait.forSuccessfulCommand(command)` | Shell command exits 0 in container                  |
|  [07]   | `Wait.forAll([...])`                 | Every listed strategy passes                        |

- `container.getHost()` and `container.getMappedPort(port)` give the address clients dial
- `{ deleteOnExit: false }` in `build` keeps an image built from a suite's `Dockerfile` for later runs
- Engines answer at a `unix://` or `tcp://` address, as Testcontainers refuses an `ssh://` `DOCKER_HOST`
- Engines in a virtual machine take `TESTCONTAINERS_HOST_OVERRIDE=<guest>` unless the machine forwards published ports to loopback
- Sockets outside `/var/run/docker.sock` take `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock`, the path inside the engine's machine

## [02]-[WORKERS]

Workers suites (`*.workers.test.ts`) run inside `workerd` through `@cloudflare/vitest-plugin`, in a Vitest project of their own:

```ts
import { cloudflareTest } from '@cloudflare/vitest-plugin';
import { defineConfig } from 'vitest/config';

export default defineConfig({
    plugins: [cloudflareTest({ config: true })],
    test: { include: ['**/*.workers.test.ts'] },
});
```

`config: true` reads the Worker from `cloudflare.config.ts`, where bindings are declared:

```ts
import { bindings, defineConfig, defineWorker } from '@cloudflare/config/public';

export default defineConfig({
    worker: defineWorker({ name: 'store', compatibilityDate: '<yyyy-mm-dd>', env: { DB: bindings.d1() } }),
});
```

Tests read live bindings from `cloudflare:workers` and clear them per test:

```ts
import { D1Client } from '@effect/sql-d1';
import { assert, layer } from '@effect/vitest';
import { reset } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Effect, Layer } from 'effect';
import { SqlClient } from 'effect/sql';

const database = Layer.provide(D1Client.layer({ db: env.DB }), Layer.effectDiscard(Effect.promise(reset)));

layer(database, { buildPerTest: true, excludeTestServices: true })('d1', (it) => {
    it.effect(
        'answers a query',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            assert.deepStrictEqual(yield* sql`SELECT 1 AS one`, [{ one: 1 }]);
        }),
    );
});
```

- `createExecutionContext`, `createScheduledController`, and `createMessageBatch` of `cloudflare:test` call a handler directly
- `nx run <project>:typegen` writes binding types beside the Worker config, and runtime types unless a project uses `@cloudflare/workers-types`
- Assertions shared with Node suites sit in a module that takes its platform layer as a parameter
