---
name: testing
description: "Use when writing, running, or debugging TypeScript tests, covering Vitest and @effect/vitest, isolation and diagnostics, type tests, benchmarks, TestClock, TestConsole, TestTerminal, TestSchema, contract clients, service doubles, generated inputs, UI and TUI testing, browser and Workers suites, containers, and Playwright"
---

# [TYPESCRIPT_TESTING]

Suites run by Vitest and Playwright. Use `code:test` for test design and `typescript:debugging` for attaching to a runner.

[REFERENCES]:
- [01]-[VITEST](references/vitest.md): Isolation, projects, harness presets, diagnostics, fixtures, `makeMethods`, type tests, and benchmarks
- [02]-[CLIENTS](references/clients.md): In-memory contract clients, ephemeral-port servers, and routed `fetch`
- [03]-[DOUBLES](references/doubles.md): Platform service doubles, `TestTerminal`, CLI runs, model doubles, and module mocks
- [04]-[GENERATED](references/generated.md): Schema-derived arbitraries, property checks, shrinking, replay tokens, and `TestSchema.Asserts`
- [05]-[UI](references/ui.md): `effect/ui/testing`, `effect/ui/html/testing`, `@effect/ui-opentui/testing`, Vitest browser mode, and Playwright
- [06]-[ENVIRONMENTS](references/environments.md): Containers and Cloudflare Workers suites

## [01]-[SELECTION]

Packages supply the harness of each domain:

| [INDEX] | [DOMAIN]                  | [MODULES]                                                                                                    |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Runner and assertions     | `vitest`, `@effect/vitest`, `@effect/vitest/utils`                                                           |
|  [02]   | Test services             | `TestClock`, `TestConsole`, `TestTerminal`, `TestSchema.Asserts` (`effect/testing`)                          |
|  [03]   | Generated inputs          | `Arbitrary` (`effect`) through `it.prop` and `it.effect.prop`                                                |
|  [04]   | Contract clients          | `HttpApiTest`, `McpTest`, `RpcTest`, `GraphQLClient.makeTest`, `ChatTest`, `NodeHttpServer.layerTest`        |
|  [05]   | Cluster and workflow      | `Entity.makeTestClient`, `TestRunner.layer`, `WorkflowEngine.layerMemory`                                    |
|  [06]   | Platform doubles          | `FileSystem.make`, `Stdio.layerTest`, `TestTerminal.layer`, `ChildProcessSpawner.make`                       |
|  [07]   | UI and TUI testing        | `effect/ui/testing`, `effect/ui/html/testing`, `@effect/ui-opentui/testing`                                  |
|  [08]   | Browser and accessibility | `@vitest/browser-playwright`, `@playwright/test`, `html-validate`, `axe-core`, `@axe-core/playwright`        |
|  [09]   | Containers and Workers    | `testcontainers`, `@testcontainers/*`, `@cloudflare/vitest-plugin` (`cloudflare:test`, `cloudflare:workers`) |

Runs stay narrow and fail loudly:
- `vitest run <file> -t '<title>'` runs one case
- `allowOnly: false` and `update: 'none'` fail a run holding a `.only` or a missing snapshot
- `silent: 'passed-only'` prints console output of failing tests alone, and `truncateThreshold: 0` prints whole diffs
- Waits state their own deadline inside a test, and `testTimeout` catches a hang
- Nondeterministic tests take a controlled clock, seed, or event in place of `retry` and `flakyTest`

## [02]-[EFFECT_VITEST]

`@effect/vitest` runs an effect as a test and closes its scope at the end:

| [INDEX] | [MEMBER]                               | [SERVICES]                         | [USE]                                     |
| :-----: | :------------------------------------- | :--------------------------------- | :---------------------------------------- |
|  [01]   | `it.effect`                            | `TestClock`, `TestConsole`         | Logic over time, retries, schedules, logs |
|  [02]   | `it.live`                              | Live services                      | Sockets, processes, files, real deadlines |
|  [03]   | `layer(L, options)(name, (it) => ...)` | `L`, test services unless excluded | Shared layer across a block               |
|  [04]   | `it.effect.each(rows)`                 | Same as `it.effect`                | Parameterized cases via Vitest `it.for`   |
|  [05]   | `it.prop`, `it.effect.prop`            | Same as tester, no fixtures        | Property checks over schemas/arbitraries  |
|  [06]   | `makeMethods(test.extend(...))`        | Vitest fixtures                    | Effect tests reading typed fixtures       |
|  [07]   | `beforeAll`, `beforeEach`              | Hook scope alone                   | Auto-scoped Effect setup and teardown     |

Shared services, parameters, and expected failures each have a registration form:

```ts
import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Context, Effect, HashMap, Layer, Option, Ref, Schema } from 'effect';

class Conflict extends Schema.TaggedError<Conflict>()('Conflict', { key: Schema.String }) {}

class Ledger extends Context.Service<Ledger>()('test/Ledger', {
    make: Effect.gen(function* () {
        const totals = yield* Ref.make(HashMap.empty<string, number>());
        return {
            find: (key: string) => Effect.map(Ref.get(totals), HashMap.get(key)),
            open: (key: string, total: number) =>
                Ref.getAndUpdate(
                    totals,
                    HashMap.modifyAt(
                        key,
                        Option.orElseSome(() => total),
                    ),
                ).pipe(
                    Effect.filterOrFail(
                        (held) => !HashMap.has(held, key),
                        () => new Conflict({ key }),
                    ),
                    Effect.asVoid,
                ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

layer(Ledger.layer, { buildPerTest: true })('Ledger', (it) => {
    it.effect.each([{ total: 0 }, { total: 7 }])(
        'opens at $total and refuses the same key',
        Effect.fnUntraced(function* ({ total }) {
            const ledger = yield* Ledger;
            yield* ledger.open('a', total);
            assertSome(yield* ledger.find('a'), total);
            assert.deepStrictEqual(yield* Effect.flip(ledger.open('a', total)), new Conflict({ key: 'a' }));
        }),
    );
});
```

- `layer` builds once per block and fails the block when its build fails, and `buildPerTest: true` builds for each test
- Nested `it.layer` blocks reuse parent services, and a block under a `buildPerTest` parent builds per test as well
- `excludeTestServices: true` keeps the live clock and console for sockets, containers, and processes
- Effect-valued `beforeAll` and `beforeEach` hooks hold their scope until teardown and take no service but `Scope`
- `@effect/vitest/utils` assertions narrow their subject (`assertSome`, `assertSuccess`, `assertExitFailure`, `assertInstanceOf`)
- `assertEquals` compares through `Equal.equals`, `assert.deepStrictEqual` by structure
- `Effect.flip` turns an expected failure into a value, and `Effect.exit` keeps a defect or an interruption
- `expect.schemaMatching(Schema.toStandardSchemaV1(S))` matches a field with a value that changes by run

## [03]-[TEST_SERVICES]

`TestClock` starts at epoch 0 and moves as a test advances it, so waits of any length run at once:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Fiber, Number, Ref, Schedule } from 'effect';
import { TestClock } from 'effect/testing';

it.effect(
    'polls each minute',
    Effect.fnUntraced(function* () {
        const polls = yield* Ref.make(0);
        const polling = yield* Effect.forkChild(Effect.repeat(Ref.update(polls, Number.increment), Schedule.spaced('1 minute')));
        yield* TestClock.adjust('3 minutes');
        assert.strictEqual(yield* Ref.get(polls), 4);
        yield* Fiber.interrupt(polling);
    }),
);
```

- Sleeping work runs in a forked fiber, as a test that sleeps before `TestClock.adjust` waits on itself
- Absence is proven by adjusting past the last scheduled deadline
- `TestClock.withLive(effect)` runs one effect on the live clock
- `TestConsole.logLines` and `errorLines` read captured `Console` output
- Doubles signal through `Deferred` or `Queue`, and live waits end in `Effect.timeoutOrElse` or `expect.poll`
- Servers listen on port 0, and files go in a scoped temporary folder
