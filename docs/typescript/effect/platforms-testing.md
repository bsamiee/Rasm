# [EFFECT_PLATFORMS_TESTING]

Platform subpath imports, deterministic testing services, property-based testing, Vitest helpers, and doc tooling over `@effect/platform-*`, `effect/testing`, and `@effect/{vitest,doctest,docgen}` 4.2.1.

## [01]-[PLATFORM_PACKAGES]

Six `@effect/platform-*@4.2.1` packages implement host services (`FileSystem`, `HttpServer`, `Socket`, `ChildProcessSpawner`, `Worker`, `Redis`, `Crypto`):

| [INDEX] | [PACKAGE]                      | [RUNTIME]   | [SUBPATHS]                                                                         |
| :-----: | :----------------------------- | :---------- | :--------------------------------------------------------------------------------- |
|  [01]   | `@effect/platform-node`        | Node 27     | `NodeRuntime`, `NodeServices`, `NodeHttpServer`, `NodeFileSystem`, `NodeRedis`     |
|  [02]   | `@effect/platform-node-shared` | Node-compat | `NodeRuntime`, `NodeFileSystem`, `NodePath`, `NodeCrypto`, `NodeDns`, `NodeSocket` |
|  [03]   | `@effect/platform-browser`     | Browser     | `BrowserRuntime`, `BrowserHttpClient`, `BrowserWorker`, `Clipboard`, `IndexedDb`   |
|  [04]   | `@effect/platform-cloudflare`  | Workers     | `CloudflareCluster`, `CloudflareDurableObjects`, `CloudflarePersistedQueue`        |
|  [05]   | `@effect/platform-bun`         | Bun         | `BunRuntime`, `BunServices`, `BunHttpServer`, `BunFileSystem`, `BunWorker`         |
|  [06]   | `@effect/platform-deno`        | Deno        | `DenoRuntime`, `DenoServices`, `DenoHttpServer`, `DenoFileSystem`, `DenoWorker`    |

Subpath-only import contract:
- Oxlint blocks root barrel imports of `@effect/platform-{browser,bun,cloudflare,deno,node}`
- Import exact module subpaths (`@effect/platform-node/NodeRuntime`), root barrels evaluate every host service module on load

## [02]-[EFFECT_TESTING]

`effect/testing` exports 4 deterministic test services, complemented by `effect/Random` and `effect/Arbitrary`:

| [INDEX] | [MODULE]                      | [ROLE]                                                                                            |
| :-----: | :---------------------------- | :------------------------------------------------------------------------------------------------ |
|  [01]   | `effect/testing/TestClock`    | Virtual clock (`adjust`, `setTime`, `layer`) advancing timers and schedules without wall time     |
|  [02]   | `effect/testing/TestConsole`  | Console (`logLines`, `errorLines`, `warnLines`, `infoLines`, `debugLines`, `traceLines`, `layer`) |
|  [03]   | `effect/testing/TestSchema`   | Schema codec round-trip and decode/encode failure assertion harness                               |
|  [04]   | `effect/testing/TestTerminal` | Scriptable TTY input and output capture for `effect/cli` and terminal tests                       |
|  [05]   | `effect/Random`               | Deterministic PRNG via `Random.withSeed(seed)` (replaces v3 `TestRandom`)                         |
|  [06]   | `effect/Arbitrary`            | Native property-based testing (`schema`, `checkEffect`, `sampleEffect`, `Replay`, `Falsified`)    |

## [03]-[VITEST_DOCTEST_DOCGEN]

Testing and documentation packages pinned at `4.2.1` in `pnpm-workspace.yaml`:

| [INDEX] | [PACKAGE]         | [ROLE]                                                                                                               |
| :-----: | :---------------- | :------------------------------------------------------------------------------------------------------------------- |
|  [01]   | `@effect/vitest`  | Re-exports `vitest` with `it.effect` (`TestClock`), `it.live`, `it.prop`, `layer`, `flakyTest`, `addEqualityTesters` |
|  [02]   | `@effect/doctest` | Compiles and executes TypeScript JSDoc examples as Vitest tests (`vitest >=5.0.0-0` peer rule)                       |
|  [03]   | `@effect/docgen`  | CLI binary `docgen` and `./schema.json` generating API reference Markdown and checked examples                       |

`@effect/vitest` rules:
- `it.effect` runs inside a `Scope` with `TestClock`; `it.live` uses the real system `Clock`
- `layer(Layer)` shares one built layer across a `describe` block with scoped teardown
- `it.prop` and `it.effect.prop` accept `Schema` or `Arbitrary` tuples and keyed records directly
- `addEqualityTesters()` calls `expect.addEqualityTesters([])` in `@effect/vitest@4.2.1` and registers no testers; convert `Equal` values to arrays
