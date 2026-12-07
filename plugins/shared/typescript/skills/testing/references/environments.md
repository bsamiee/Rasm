# [ENVIRONMENTS]

## [01]-[CONTAINERS]

External services unavailable in process (PostgreSQL, ClickHouse, S3, SSH) run in containers via `testcontainers`, dedicated module packages (`@testcontainers/postgresql`), or a suite `Dockerfile`:

| [INDEX] | [SOURCE]           | [FORM]                                                                     |
| :-----: | :----------------- | :------------------------------------------------------------------------- |
|  [01]   | Module package     | `new PostgreSqlContainer(image)`, `new ClickHouseContainer(image)`         |
|  [02]   | Published image    | `new GenericContainer(image)` with ports, environment, and a wait strategy |
|  [03]   | Suite `Dockerfile` | `GenericContainer.fromDockerfile(dir).withBuildkit().build(name, options)` |

Started containers implement `Symbol.asyncDispose` (`stop()`), integrating directly with `Effect.acquireDisposable`. Start one container per file in an outer `layer` and isolate each test with its own database in a nested `buildPerTest: true` layer:

```ts
class Postgres extends Context.Service<Postgres, { readonly container: StartedPostgreSqlContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('test/Postgres') {
    static readonly layer = Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer('postgres:19-alpine').withCommand(['postgres', '-c', 'fsync=off', '-c', 'synchronous_commit=off', '-c', 'full_page_writes=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()));
        const admin = Context.get(yield* Layer.build(PgClient.layer({ url: Redacted.make(container.getConnectionUri()) })), SqlClient.SqlClient);
        return { container, admin, created: yield* Ref.make(0) };
    }).pipe(Layer.effect(Postgres));
    static readonly database = Layer.unwrap(
        Effect.gen(function* () {
            const { container, admin, created } = yield* Postgres;
            const name = `test_${yield* Ref.updateAndGet(created, Number.increment)}`;
            yield* Effect.acquireRelease(admin`CREATE DATABASE ${admin(name)}`, () => Effect.orDie(admin`DROP DATABASE ${admin(name)} WITH (FORCE)`));
            return PgClient.layer({ url: Redacted.make(Object.assign(new URL(container.getConnectionUri()), { pathname: name }).href) });
        }),
    );
}

layer(Postgres.layer, { excludeTestServices: true, concurrent: true })('postgres', (outer) => outer.layer(Postgres.database, { buildPerTest: true })(cases));
```

Container performance, readiness, and port rules:
- Disable durability (`withTmpFs({ '<data dir>': 'rw' })`, `fsync=off`, `synchronous_commit=off`, `full_page_writes=off`)
- Force-drop test databases on release (`WITH (FORCE)` on PostgreSQL, `SYNC` on ClickHouse) to avoid open-connection blocks
- Check `{ exitCode, output, stdout }` from `container.exec(words)`; inject files via `withCopyFilesToContainer` or `withCopyContentToContainer`
- Bound startup via `withStartupTimeout(ms)` (60 seconds default, 120 seconds on `PostgreSqlContainer`) and wait on real readiness signals:

| [INDEX] | [STRATEGY]                           | [READY_WHEN]                                        |
| :-----: | :----------------------------------- | :-------------------------------------------------- |
|  [01]   | None set                             | Container health check if present, else open ports  |
|  [02]   | `Wait.forListeningPorts()`           | Every exposed port accepts on host and in container |
|  [03]   | `Wait.forHealthCheck()`              | Container reports healthy                           |
|  [04]   | `Wait.forHttp(path, port)`           | Path returns `response.ok` or `forStatusCode(code)` |
|  [05]   | `Wait.forLogMessage(text, n)`        | Log matches string or `RegExp` `n` times            |
|  [06]   | `Wait.forSuccessfulCommand(command)` | `/bin/sh -c <command>` exits 0 inside container     |
|  [07]   | `Wait.forAll([...])`                 | Every listed strategy passes                        |

- Dial exposed ports via `container.getHost()` and `container.getMappedPort(port)`; lease fixed internal port ranges via a scoped `Queue`
- Pass `{ deleteOnExit: false }` to `fromDockerfile(...).build` to keep built test images cached across runs
- Point VM-backed Docker engines at `DOCKER_HOST` and set `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock` for the reaper

## [02]-[WORKERS]

Cloudflare Workers suites run `*.workers.test.ts` inside `workerd` via `@cloudflare/vitest-plugin` (`cloudflareTest({ config: true })`), keeping Node tests in a sibling project excluding `*.workers.test.ts`:
- `config: true` loads `cloudflare.config.ts` (string overrides path; `miniflare` merges over Worker; `config` rejects `wrangler` beside it)
- Declare bindings via `cf/config` (`defineConfig`, `defineWorker`, `bindings`) and run `cf workers types --include-runtime=false`:

```ts
export default defineConfig({ worker: defineWorker({ name: 'store', compatibilityDate: '2026-10-01', env: { DB: bindings.d1() } }) });
```

- Import live bindings from `cloudflare:workers` `env` (`cloudflare:test` `env` and `SELF` are deprecated)
- Run `reset()` from `cloudflare:test` in a `buildPerTest: true` layer to wipe bindings per test
- Invoke handlers directly with `createExecutionContext`, `createScheduledController`, and `createMessageBatch` from `cloudflare:test`:

```ts
layer(D1Client.layer({ db: env.DB }).pipe(Layer.provide(Layer.effectDiscard(Effect.promise(reset)))), { buildPerTest: true, excludeTestServices: true })('d1', (it) => { ... });
```

- Configure `tsconfig.worker.json` with `@cloudflare/workers-types/experimental`, `@cloudflare/vitest-plugin/types`, and `.cloudflare/types`
- Configure `tsconfig.node.json` with `types: ['node']` and exclude `*.workers.test.ts`
- Share cross-runtime assertions in neutral helper modules taking differing platform layers as parameters
