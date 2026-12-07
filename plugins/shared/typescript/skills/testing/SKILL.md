---
name: testing
description: "Use when writing, running, or debugging TypeScript tests, covering Vitest and @effect/vitest, isolation and diagnostics, type tests, benchmarks, TestClock, TestConsole, TestTerminal, TestSchema, contract clients, service doubles, generated inputs, UI and TUI testing, browser and Workers suites, containers, and Playwright"
---

# [TYPESCRIPT_TESTING]

Covers suites executed by Vitest and Playwright. Use `code:test` for test design, oracles, case selection, and grading.

[REFERENCES]:
- [01]-[VITEST](references/vitest.md): Isolation, diagnostics, fixtures, `makeMethods`, type tests, and benchmarks
- [02]-[CLIENTS](references/clients.md): In-memory contract clients, ephemeral-port servers, and routed `fetch`
- [03]-[DOUBLES](references/doubles.md): Platform service doubles, `TestTerminal`, CLI runs, model doubles, and module mocks
- [04]-[GENERATED](references/generated.md): Schema-derived arbitraries, property checks, shrinking, replay tokens, and `TestSchema.Asserts`
- [05]-[UI](references/ui.md): `effect/ui/testing`, `effect/ui/html/testing`, `@effect/ui-opentui/testing`, Vitest browser mode, and Playwright
- [06]-[ENVIRONMENTS](references/environments.md): Containers and Cloudflare Workers suites

## [01]-[SELECTION]

Tests select package primitives before writing custom doubles or harnesses:

| [INDEX] | [DOMAIN]                  | [MODULES]                                                                                                    |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Runner and assertions     | `vitest`, `@effect/vitest`, `@effect/vitest/utils`                                                           |
|  [02]   | Test services             | `TestClock`, `TestConsole`, `TestTerminal`, `TestSchema.Asserts` (`effect/testing`)                          |
|  [03]   | Generated inputs          | `effect/Arbitrary` through `it.prop` and `it.effect.prop`                                                    |
|  [04]   | Contract clients          | `HttpApiTest`, `McpTest`, `RpcTest`, `GraphQLClient.makeTest`, `ChatTest`, `NodeHttpServer.layerTest`        |
|  [05]   | Cluster and workflow      | `Entity.makeTestClient`, `TestRunner.layer`, `WorkflowEngine.layerMemory`                                    |
|  [06]   | Platform doubles          | `FileSystem.make`, `Stdio.layerTest`, `TestTerminal.layer`, `ChildProcessSpawner.make`                       |
|  [07]   | UI and TUI testing        | `effect/ui/testing`, `effect/ui/html/testing`, `@effect/ui-opentui/testing`                                  |
|  [08]   | Browser and accessibility | `@vitest/browser-playwright`, `@playwright/test`, `html-validate`, `axe-core`, `@axe-core/playwright`        |
|  [09]   | Containers and Workers    | `testcontainers`, `@testcontainers/*`, `@cloudflare/vitest-plugin` (`cloudflare:test`, `cloudflare:workers`) |
|  [10]   | Fiber leak detection      | `FiberDiagnostics` (`effect`)                                                                                |

Execution rules:
- Run targeted cases via `vitest run <file> -t '<title>'`; set `allowOnly: false` and `update: 'none'` to fail `.only` tests or missing snapshots
- `testTimeout` and `hookTimeout` cap hangs alone; state explicit deadlines on waits in tests
- `silent: 'passed-only'` hides passing console output while printing failing output; `truncateThreshold: 0` prints complete diffs
- Keep `flakyTest` and Vitest `retry` out of suites

## [02]-[EFFECT_VITEST]

`@effect/vitest` runs scoped effects as tests and closes each test scope on completion:

| [INDEX] | [MEMBER]                               | [SERVICES]                         | [USE]                                     |
| :-----: | :------------------------------------- | :--------------------------------- | :---------------------------------------- |
|  [01]   | `it.effect`                            | `TestClock`, `TestConsole`         | Logic over time, retries, schedules, logs |
|  [02]   | `it.live`                              | Live services                      | Sockets, processes, files, real deadlines |
|  [03]   | `layer(L, options)(name, (it) => ...)` | `L`, test services unless excluded | Shared layer across a block               |
|  [04]   | `it.effect.each(rows)`                 | Same as `it.effect`                | Parameterized cases via Vitest `it.for`   |
|  [05]   | `it.prop`, `it.effect.prop`            | Same as tester, no fixtures        | Property checks over schemas/arbitraries  |
|  [06]   | `makeMethods(test.extend(...))`        | Vitest fixtures                    | Effect tests reading typed fixtures       |
|  [07]   | `beforeAll`, `beforeEach`              | Hook scope alone                   | Auto-scoped Effect setup and teardown     |

Registration and assertion rules:
- `layer` blocks expose `Vitest.MethodsNonLive` (`it.effect`, `it.prop`, `it.layer`, `it.flakyTest`, and base Vitest `it`), omitting `it.live` alone
- Pass `excludeTestServices: true` to `layer` for live sockets, containers, or processes
- Failed layer builds fail the block unless `{ buildPerTest: true }` is set; nested blocks inherit `buildPerTest: true` and ignore `timeout`
- Nested `it.layer` blocks fork their parent memo map, reusing parent services
- Effect-aware `beforeAll` and `beforeEach` close their `Scope` at teardown, interrupt on hook timeout, and accept zero extra services
- Write bodies as `Effect.fnUntraced(function* () { ... })` and interpolate row fields (`'$case refuses $input'`) in `each` titles
- Compare structured facts with `assert.deepStrictEqual`; compare `Equal.equals` types with `assertEquals` (`addEqualityTesters()` is a no-op)
- `@effect/vitest/utils` provides narrowing assertions: `assertEquals`, `assertSome`, `assertNone`, `assertSuccess`, `assertFailure`, `assertExit*`
- Additional utilities cover `assertDefined`, `assertUndefined`, `assertTrue`, `assertFalse`, `assertInclude`, `assertMatch`, and `assertInstanceOf`
- Assert expected failures via `Effect.flip` checking `reason._tag` and subject; keep defects/interrupts via `Effect.exit`
- Match dynamic run fields via `expect.schemaMatching(Schema.toStandardSchemaV1(S))`
- Detect leaked fibers and unjoined defects with `FiberDiagnostics.make()`, `Effect.withSupervisor`, `settle`, `snapshot`, and `unjoinedDefects`

## [03]-[TEST_SERVICES]

`TestClock` starts at epoch 0 and advances strictly through `TestClock.adjust(duration)` and `TestClock.setTime(millis)`:
- Fork sleeping effects with `Effect.forkChild`, advance `TestClock`, then join and assert; verify absence by adjusting past every scheduled deadline
- Use `TestClock.withLive(effect)` to run one live-clock operation inside `it.effect`
- Unadvanced sleeps log `A test is using time, but is not advancing the test clock` after one second; move `TestClock` in place of `vi.useFakeTimers`
- `TestConsole.logLines` and `TestConsole.errorLines` read captured `Console` output
- Synchronize async doubles via `Deferred`, `Queue`, or `Ref`; bound `it.live` waits with `Effect.timeoutOrElse` and browser waits with `expect.poll`
- Acquire temp paths via `fs.makeTempDirectoryScoped()` or `mkdtempDisposableSync`, listen on port 0, and release non-Effect handles via `using`
