# [ENVIRONMENTS]

## [01]-[CONTAINERS]

Services a suite cannot run in process (PostgreSQL, ClickHouse, S3, sshd) start in containers through `testcontainers`, a module package (`@testcontainers/postgresql`) where one exists, or a suite `Dockerfile`:

| [INDEX] | [SOURCE]           | [FORM]                                                                     |
| :-----: | :----------------- | :------------------------------------------------------------------------- |
|  [01]   | Module package     | `new PostgreSqlContainer(image)`, `new ClickHouseContainer(image)`         |
|  [02]   | Published image    | `new GenericContainer(image)` with ports, environment, and a wait strategy |
|  [03]   | Suite `Dockerfile` | `GenericContainer.fromDockerfile(dir).withBuildkit().build(name, opts)`    |

Started containers implement `Symbol.asyncDispose` as `stop()`, so `Effect.acquireDisposable` owns each one and scope close stops it. Suites build one container per file in an outer `layer` and give each test its own database in an inner block with `buildPerTest: true`:

```ts
class Postgres extends Context.Service<Postgres, { readonly container: StartedPostgreSqlContainer; readonly admin: SqlClient.SqlClient; readonly created: Ref.Ref<number> }>()('test-database/postgres.test/Postgres') {
    static readonly layer = Effect.gen(function* () {
        const container = yield* Effect.acquireDisposable(Effect.promise(() => new PostgreSqlContainer('postgres:19.0-alpine3.24').withCommand(['postgres', '-c', 'fsync=off', '-c', 'synchronous_commit=off', '-c', 'full_page_writes=off']).withTmpFs({ '/var/lib/postgresql': 'rw' }).start()));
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

Data a test run discards needs no durability:
- `withTmpFs({ '<data dir>': 'rw' })` keeps a database's files in memory, and server flags turn off what protects them across a crash (`fsync`, `synchronous_commit`, `full_page_writes`)
- Databases a test creates drop with force at release (`WITH (FORCE)` on PostgreSQL, `SYNC` on ClickHouse), as an open connection blocks a plain drop
- `container.exec(words)` runs a command inside a started container, its `{ exitCode, output, stdout }` read before the test trusts it
- `withCopyFilesToContainer` and `withCopyContentToContainer` place keys and configuration a test generated before start

`start()` returns once a wait strategy passes, bounded by `withStartupTimeout(ms)` (60 seconds by default, 120 for `PostgreSqlContainer`):

| [INDEX] | [STRATEGY]                           | [READY_WHEN]                                         |
| :-----: | :----------------------------------- | :--------------------------------------------------- |
|  [01]   | None set                             | Health check of container or image, else ports below |
|  [02]   | `Wait.forListeningPorts()`           | Each exposed port accepts on host and in container   |
|  [03]   | `Wait.forHealthCheck()`              | Docker reports container healthy                     |
|  [04]   | `Wait.forHttp(path, port)`           | Path answers `response.ok`, or `forStatusCode(code)` |
|  [05]   | `Wait.forLogMessage(text, n)`        | Log holds text or `RegExp` match `n` times           |
|  [06]   | `Wait.forSuccessfulCommand(command)` | `/bin/sh -c <command>` exits 0 inside container      |
|  [07]   | `Wait.forAll([...])`                 | Every listed strategy passes                         |

Servers that listen before they serve take the signal they print when serving (`Wait.forLogMessage('Server listening on 0.0.0.0 port 22.')`, `Wait.forHttp('/health/ready', 9000)`), as an open port alone passes before requests succeed. Module packages set their own (`PostgreSqlContainer` waits for health check and ports).

Ports follow who binds them:
- Container ports declared through `withExposedPorts(port)` map to a free host port the engine chooses, and tests dial `container.getHost()` at `container.getMappedPort(port)`
- Programs a test starts that bind a port it names take the port a `node:net` `BoundSocket` binds and closes (an `ssh -L` bind address, a served product)
- Listeners a test opens listen on port 0 and read the bound port from their address
- Concurrent tests binding ports inside one container lease them from a fixed exposed range through a `Queue` under `Effect.acquireRelease`, returning each at release
- Images a suite builds pass `{ deleteOnExit: false }` to `build`, keeping the image cached across runs outside the reaper's session

Testcontainers reaches the engine `DOCKER_HOST` names, and an engine inside a VM (Colima) takes `TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE=/var/run/docker.sock`, the socket inside the VM the reaper container mounts.

## [02]-[WORKERS]

Suites naming `@cloudflare/vitest-plugin` split into project `<name> node`, excluding `**/*.workers.test.ts`, and project `<name> workers`, running those files in workerd under `cloudflareTest({ config: true })`:
- `config: true` loads `cloudflare.config.ts` from the suite folder, a string names another path, and `miniflare` options merge over its Worker
- `config` refuses `wrangler` beside it, and config functions read `ctx.mode` as `test`
- Workers declaring `entrypoint` set `main`, and suites declaring none call their bindings directly

`cloudflare.config.ts` declares a Worker and its bindings through `cf/config`:

```ts
export default defineConfig({ worker: defineWorker({ name: 'database', compatibilityDate: '2026-10-01', env: { DB: bindings.d1() } }) });
```

Bindings reach tests through `env` of `cloudflare:workers`, and `env` and `SELF` of `cloudflare:test` are deprecated:
- `cf workers types --include-runtime=false` writes `.cloudflare/types` from that file, run before each type check
- `reset()` of `cloudflare:test` deletes every attached binding's data, and a layer built per test runs it first, so each test starts empty
- `cloudflare:test` also creates handler arguments (`createExecutionContext`, `createScheduledController`, `createMessageBatch`) and drives Durable Objects, D1 migrations, and Workflows

```ts
layer(D1Client.layer({ db: env.DB }).pipe(Layer.provide(Layer.effectDiscard(Effect.promise(reset)))), { buildPerTest: true, excludeTestServices: true })('d1', (it) => { ... });
```

Type programs split by runtime, and suite `tsconfig.json` holds `"files": []` and references both:
- `tsconfig.worker.json` takes `types` `@cloudflare/workers-types/experimental` and `@cloudflare/vitest-plugin/types`, and includes Workers tests, files they import, `cloudflare.config.ts`, and `.cloudflare/types`
- `tsconfig.node.json` takes `types` `node` and excludes `*.workers.test.ts`
- Cases both runtimes run sit in one file exporting a function of the differing service (`signatures(crypto)`), each runtime file passing its layer

## [03]-[PROGRAMS]

Programs implementing a contract independently serve as reference oracles, each pinned where its ecosystem pins tools:

| [INDEX] | [PROGRAM]                   | [PIN]                          |
| :-----: | :-------------------------- | :----------------------------- |
|  [01]   | `conformance` MCP scenarios | Tool lock of the workspace     |
|  [02]   | Vendor webhook libraries    | `devDependencies` of the suite |
|  [03]   | `sh`, `bash`, `zsh`, `dash` | Host OS                        |

`conformance server` checks a served MCP endpoint per scenario against a baseline of expected failures:
- Tests serve the endpoint on `127.0.0.1` port 0 and run `conformance server --url <url> --scenario <id> --expected-failures <yaml> --output-dir <dir>`
- `conformance` exits 1 on an unexpected failure and on a baseline entry that now passes, so a stale entry fails as a regression does
- `expected-failures.yaml` lists scenario ids under `server:`, each under a comment naming its cause outside the library
- Assertions read `checks.json` beside exit 0, as a scenario that ran no check also exits 0
- Test task inputs name the pinned `conformance` release, so a new release reruns the suite

Reference libraries exchange values with code under test in both directions:
- Reference verifies what code under test signs, and code under test verifies what reference signs (`standardwebhooks`, `svix`, `stripe`, `@octokit/webhooks-methods`)
- Exchanges run under `it.live`, as references read the system clock, and known-answer vectors run under `it.effect` at a `TestClock` instant

Real shells run each script whose static reading a test checks, recording what they executed:
- `PATH` names a temporary `bin` alone, holding a `rec` script that appends its arguments, folder, name, and input to `$RECORD`
- `extendEnv: false`, `HOME`, `ZDOTDIR`, and `BASH_ENV` point at empty temporary files, so no startup file of the machine runs
- Shell binaries resolve from the inherited `PATH` that `Config.String('PATH')` reads, before the child's environment replaces it
- Assertions compare invocations read from source with records each shell wrote, per dialect

## [04]-[NX_WORKSPACES]

Nx plugin and executor suites run against a workspace in a temporary folder:
- Workspace fixtures create `realpath(mkdtemp('<tmpdir>/nx-workspace-'))`, `chdir` into it, set Nx's workspace root, and set `NX_DAEMON=false`, restoring each at release
- Working folder and workspace root are process-wide, so a file reading a workspace fixture runs its tests in sequence
- Files needing one expensive graph for many assertions build it in a file-scoped fixture (`test.extend('<name>', { scope: 'file' }, ...)`)
- Graph tests bind options into `createNodes` and `createDependencies` and build the graph in process with no daemon
- Packages a workspace runs link into its `node_modules`, and each package's `bin` into `node_modules/.bin`

Tool runs, remote caches, and missing tools take these forms:
- Spawned tools take the test's remaining time as `timeout`, and a `node` child `--process-timeout` 5 seconds below it
- Child `nx` runs take an environment with daemon, TUI, and color off and `node_modules/.bin` first on `PATH`
- Child environments drop inherited `NX_*`, `VITEST*`, `npm_*`, `NODE_ENV`, `NO_COLOR`, `VIRTUAL_ENV`, and `GITHUB_ACTIONS`, so a child run reads no parent state
- `PATH` set to a folder of `#!/bin/sh` scripts alone leaves every unscripted tool missing
- Shims in a folder prepended to `PATH` strip their own entry to run the real tool (`PATH="${PATH#*:}" exec uv "$@"`)
- Remote cache tests serve a scoped HTTP cache on port 0 storing `PUT` bodies by URL
- Cache answers are 401 without a matching bearer token, 404 for an absent entry, and 200 otherwise
- Configurations naming a port take one a test listened on and closed, and listeners a test keeps close at test end

Effect harnesses a Vitest fixture holds take a scope from `Scope.makeUnsafe()`, closed through `Scope.close(scope, Exit.void)` in `onCleanup`, and run through `Effect.provideService(<harness>, Scope.Scope, scope)`.
