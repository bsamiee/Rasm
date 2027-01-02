---
name: typescript-testing
description: "Use when writing, fixing, or reviewing TypeScript tests, covering Vitest and Effect suites, real peers and doubles, controlled time, generated inputs, interfaces, and browsers"
---

# [TYPESCRIPT_TESTING]

Suites run by Vitest and Playwright, from the choice of what a test proves to its run.

- Use `code:test` for test design
- Use `code:benchmark` for benchmarks
- Use `typescript:typescript-debugging` for attaching to a runner

[REFERENCES]:
- [01]-[VITEST](references/vitest.md): Load when setting projects, isolation, or fixtures, testing inferred types, or running inside Workers
- [02]-[PEERS](references/peers.md): Load when a test needs a contract client, HTTP server, database, broker, or container
- [03]-[DOUBLES](references/doubles.md): Load when no peer runs or fails as needed, or when testing a CLI, a model caller, or a fixed import
- [04]-[GENERATED](references/generated.md): Load when a rule outgrows a table, a property fails, or a schema has its own checks
- [05]-[UI](references/ui.md): Load when testing components, server rendering, terminal interfaces, pages, or extensions

## [01]-[WORTH]

Tests earn their place by turning red for a wrong decision of the code under test. Checks in the first column stay green through every fault:

| [INDEX] | [FOUND]                                                   | [REBUILD]                                                          |
| :-----: | :-------------------------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Constant, default, or literal list equal to its own text  | Case on each side of the decision that value sets                  |
|  [02]   | Error built by the test, then its tag, fields, or message | Failure provoked through the operation raising it, its reason read |
|  [03]   | Stub's answer read back through code that passes it on    | Request the code built, or the decision it took from that answer   |
|  [04]   | Round trip through one codec as sole check                | Bytes a peer or an older release wrote, decoded to a literal       |
|  [05]   | Schema accepting a value its field types already accept   | Input that a custom check or transformation refuses                |
|  [06]   | `isFailure`, `toThrow()`, or not empty as whole verdict   | Reason and field of the failure, or exact value                    |
|  [07]   | Call list of a mock as sole verdict                       | State at the peer: stored row, written file, received request      |
|  [08]   | Package behavior (a decoder, a router, a query builder)   | Own mapping, retry, or classification around that package          |

- Refused inputs stand beside their nearest accepted neighbor, as code refusing everything passes a suite of refusals
- Refusals of a stateful operation also read the state after it, as a refusal that already wrote passes on its error alone
- One suite holds one rule, in the package owning it, and suites of callers test what they decide from its result

## [02]-[PEERS]

Choose the peer before writing the test:
1. Name the decision under test and the collaborator that decision depends on, every other collaborator staying real
2. Take the peer in that collaborator's row
3. Provoke each failure at the peer (a 503, a closed socket, a read-only folder, a duplicate key), so the client's own error mapping runs
4. Take a double where that peer cannot run on the test's host or cannot produce the failure

| [INDEX] | [CODE_MEETS]                           | [PEER]                                                                                      |
| :-----: | :------------------------------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Arguments alone                        | Direct call                                                                                 |
|  [02]   | Own Effect service                     | Its production layer over the peers of its own collaborators                                |
|  [03]   | Delay, schedule, expiry, random number | `TestClock`, `Random.withSeed`                                                              |
|  [04]   | Files                                  | Folder from `fs.makeTempDirectoryScoped()` under the platform's `FileSystem`                |
|  [05]   | HTTP or socket                         | Server on port 0 in the test's scope                                                        |
|  [06]   | Contract each side imports             | In-memory client of its family, a server on port 0 for what that client skips               |
|  [07]   | Database, broker, object store         | Engine production runs: in process where production embeds it, in a container otherwise     |
|  [08]   | Cache, limiter, or queue over a store  | `layerMemory` or `layerStoreMemory` of its module, the production store for its own queries |
|  [09]   | Child process                          | Real executable, or `process.execPath` running a script that exits, hangs, or floods output |
|  [10]   | Vendor service                         | Emulator or test layer its owner publishes, or a router answering recorded exchanges        |
|  [11]   | Host application no test loads         | Double of the members reached, its cases also run in the installed host                     |

Servers on port 0 run the whole client stack, with one answer per case the code decides on:

```ts
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, layer } from '@effect/vitest';
import { Effect, Layer } from 'effect';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { findOrder } from './orders.ts';

const Peer = HttpRouter.add(
    'GET',
    '/orders/:id',
    Effect.map(HttpRouter.params, ({ id }) =>
        id === 'a' ? HttpServerResponse.jsonUnsafe({ id, cents: 1250 }) : HttpServerResponse.empty({ status: 404 }),
    ),
);
const served = Layer.provideMerge(HttpRouter.serve(Peer, { disableListenLog: true, disableLogger: true }), layerTest);

layer(served, { excludeTestServices: true })('findOrder', (it) => {
    it.effect(
        'tells a missing order from a held one',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* findOrder('a'), { id: 'a', cents: 1250 });
            assert.deepStrictEqual((yield* Effect.flip(findOrder('b'))).reason, { _tag: 'NotFound', id: 'b' });
        }),
    );
});
```

`findOrder` requests `/orders/<id>` through `HttpClient` and fails with an error holding a `reason`.

## [03]-[EFFECT_TESTS]

`@effect/vitest` runs an effect as a test and closes its scope at the end:
- Logic over time, retries, and logs -> `it.effect`, under `TestClock` and `TestConsole`
- Sockets, processes, and real deadlines -> `it.live`, or `layer(L, { excludeTestServices: true })` for a shared layer
- Rows alike except for data -> `it.effect.each(rows)`, each row passed whole and its fields named in the title (`$total`)
- Rule over many inputs -> `it.prop` for pure code, `it.effect.prop` for effects
- Services built once for a block -> `layer(L)(name, (it) => ...)`, and `buildPerTest: true` where tests write state
- Tests of a service narrower than its block -> nested `it.layer(L)`, reusing services the outer block built

```ts
import { assert, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Effect, Layer } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { Ledger } from './ledger.ts';

layer(Layer.provide(Ledger.layer, KeyValueStore.layerMemory), { buildPerTest: true })('Ledger', (it) => {
    it.effect.each([{ total: 0 }, { total: 7 }])(
        'keeps $total when its key opens again',
        Effect.fnUntraced(function* ({ total }) {
            const ledger = yield* Ledger;
            yield* ledger.open('a', total);
            assert.strictEqual((yield* Effect.flip(ledger.open('a', total + 1)))._tag, 'Conflict');
            assertSome(yield* ledger.find('a'), total);
        }),
    );
});
```

- Vitest awaits thenables alone, so an effect returned from plain `it` or `it.each` never runs and its test passes
- `beforeAll` and `beforeEach` of `@effect/vitest` run an effect and hold its scope until teardown, with `Scope` as their one service
- Blocks under a `buildPerTest` parent build per test as well, and a failed build fails every test of its block

## [04]-[TIME]

`TestClock` starts at epoch 0 and moves as a test advances it, so delays of any length run at once:

```ts
import { assert, it } from '@effect/vitest';
import { Effect, Fiber, Number, Ref } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { placeOrder } from './orders.ts';

it.effect(
    'tries again one second after a refusal, then two',
    Effect.fnUntraced(function* () {
        const calls = yield* Ref.make(0);
        const peer = HttpClient.make((request) =>
            Effect.map(Ref.updateAndGet(calls, Number.increment), (call) =>
                HttpClientResponse.fromWeb(request, new Response(null, { status: call < 3 ? 503 : 204 })),
            ),
        );
        const placing = yield* Effect.forkChild(Effect.provideService(placeOrder('a'), HttpClient.HttpClient, peer));
        yield* TestClock.adjust('1 second');
        assert.strictEqual(yield* Ref.get(calls), 2);
        yield* TestClock.adjust('1999 millis');
        assert.strictEqual(yield* Ref.get(calls), 2);
        yield* TestClock.adjust('1 millis');
        yield* Fiber.join(placing);
        assert.strictEqual(yield* Ref.get(calls), 3);
    }),
);
```

- Sleeping work runs in a forked fiber, as a test that sleeps before `TestClock.adjust` waits on itself
- Limits take a step to just before their deadline and a step onto it, as one step past it passes for any shorter delay
- Absence is proven by adjusting past the last scheduled deadline
- `TestClock.adjust` waits for fibers it wakes until they suspend, and a promise or socket suspends them before its answer arrives
- Code with a second delay takes a peer answering inside Effect (`HttpClient.make`), as a late answer starts its next delay at the advanced time
- `TestClock.setTime` places tokens, signatures, and expiry dates in their own year
- `Date.now()` and host timers ignore `TestClock`, and code reading them takes `vi.useFakeTimers()` with `vi.advanceTimersByTimeAsync`
- `TestClock.withLive(effect)` runs one effect on the live clock
- Live waits end on a signal (`Deferred`, `Queue`) the peer completes, under `Effect.timeoutOrElse`, or on `expect.poll` where nothing signals

## [05]-[ASSERTIONS]

- `Effect.flip` turns an expected failure into a value, and `Effect.exit` keeps a defect or an interruption
- `assertEquals` compares through `Equal.equals`, `assert.deepStrictEqual` by structure
- `@effect/vitest/utils` assertions narrow their subject (`assertSome`, `assertSuccess`, `assertExitFailure`, `assertInstanceOf`)
- `expect.schemaMatching(Schema.toStandardSchemaV1(S))` matches a field with a value that changes by run
- Callbacks and detached fibers hand what they saw to a `Ref` or `Queue` the test body asserts on, as a throw inside them misses their test
- `expect.requireAssertions` counts calls of `expect` alone, so suites on `assert` leave it off
- `TestConsole.logLines` and `errorLines` read captured `Console` output

## [06]-[RUNS]

Runs stay narrow and fail loudly:
- `vitest run <file> -t '<title>'` runs one case, and `vitest run --changed <ref>` the files a change reaches
- `vitest run <file> --sequence.shuffle --repeats <n>` exposes tests leaning on order or shared state, and `--seed <seed>` replays that order
- `allowOnly: false` and `update: 'none'` fail a run holding a `.only` or a missing snapshot
- `silent: 'passed-only'` prints console output of failing tests alone, and `chaiConfig.truncateThreshold: 0` prints whole diffs
- Waits state their own deadline inside a test, and `testTimeout` catches a hang
- Nondeterministic tests take a controlled clock, seed, or event, each run giving one verdict with no second attempt
