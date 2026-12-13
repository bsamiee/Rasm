# [TYPESCRIPT_BENCHMARKS]

Benchmark projects under `tests/benchmarks/typescript/`: tools, layout, workload rules, measurements, Nx and ledger integration, and the benchmarks each package owes.

## [01]-[PACKAGES]

Vitest registers and reports benchmarks, and Rasm's provider measures them:

| [INDEX] | [PACKAGE]                | [ROLE]                    | [MEMBERS]                                                                 |
| :-----: | :----------------------- | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | `vitest` 5.2             | Registration and oracles  | `bench` fixture, `bench.compare`, `toBeSlowerThan`, `benchmark.provider`  |
|  [02]   | `tinybench` 6            | Timing engine in provider | `Bench`, `hrtimeNowTimestampProvider`, `classifyTimerSaturation`          |
|  [03]   | `node:v8`                | Heap measurement          | `startHeapProfile`, `getHeapStatistics().external_memory`                 |
|  [04]   | `@rasm/darwin/processes` | Hardware counters         | `resourceUsage` over `proc_pid_rusage(RUSAGE_INFO_V6)` through `node:ffi` |
|  [05]   | `hyperfine` 2            | Whole-process harnesses   | `--metrics`, `--export-json`                                              |
|  [06]   | `@typescript/native`     | Type-check cost           | `tsc --extendedDiagnostics` with a fresh `--tsBuildInfoFile`              |
|  [07]   | `effect` 4               | Programs under measure    | `Layer.build`, `Effect.runPromiseWith`, `Effect.runSyncWith`              |

Vitest 5 runs `bench(name, options, fn)` registrations inside an `it` body and hands each group to the module named by `benchmark.provider`, which returns one tinybench-shaped `BenchResult` per registration. `BenchmarkProvider` is experimental, and it is the one seam that adds counters, allocation profiles, output digests, and host facts to every result. `toBeSlowerThan(other, { delta })` passes when mean latency exceeds `other.latency.mean * (1 + delta)`, a mean comparison with no test.

Vitest 5.2.0-beta.2 keeps the beta.1 benchmark API, and the `pnpm-workspace.yaml` catalog names it while the installed tree holds beta.1. Its changes reach benchmarks in these places:
- Linux `forks` pools set `NODE_COMPILE_CACHE` once a project holds 10 files per worker, so benchmark `test.env` sets `NODE_DISABLE_COMPILE_CACHE=1`
- `random.string(length, alphabet)` and `random.subset(items)` join the `random` fixture for generators

Tinybench samples until both `time` and `iterations` are met, subtracts a calibrated timer overhead per sample, and exports `classifyTimerSaturation` (`zero-dominated`, `low-distinct`, `zero-mad`) for a provider to call on its samples. `setup(task, mode)` runs before warmup with `'warmup'` and before sampling with `'run'`, and a function returning `{ overriddenDuration }` reports a duration measured elsewhere.

Rejected packages:

| [INDEX] | [PACKAGE]                  | [REASON]                                                                             |
| :-----: | :------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Vitest's built-in provider | Records latency alone, with no counter, allocation profile, digest, or host record   |
|  [02]   | `node:bench`               | Fixed `samples` count and per-sample `rate`, behind `--experimental-bench`           |
|  [03]   | `mitata`                   | Own runner outside Vitest, no release since 1.0.34, counters need root on macOS      |
|  [04]   | `@codspeed/vitest-plugin`  | Replaces the provider, and its analysis mode counts code V8 never runs in production |
|  [05]   | `benchmark`, `benny`       | Archived or unmaintained                                                             |

`node:bench` adds nothing the provider lacks: its `doNotOptimize` stores the value in a module array, the same escape `BenchmarkCase` makes, and `gc: 'once'` is the provider's `setup` collection. CodSpeed's analysis mode starts Node with `--no-opt --no-maglev --always-sparkplug --predictable`, so its instruction counts describe Sparkplug code, and `proc_pid_rusage` already gives instructions of optimized code on macOS without root.

## [02]-[LAYOUT]

Each library category holds one benchmark project, and hosts and products keep their own projects beside `libraries/`:

```text
tests/benchmarks/typescript/
  libraries/<category>/       @rasm/bench-<category>, one project per libs/typescript/<category>
    package.json              devDependencies on the category's packages alone
    vitest.config.ts          vitestConfig.benchmark(import.meta.dirname, ['**/*.bench.ts'])
    tsconfig.json
    <package>.bench.ts        benchmarks of one package (vector.bench.ts for @rasm/vector)
    <package>-<module>.bench.ts  one module of a package spanning regimes (pdf-content.bench.ts)
    <concept>.ts              fixture generator or corpus shared by the category's files (corpus.ts)
    <concept>.worker.ts       worker entry a cold-start benchmark spawns
    fixtures/                 pinned inputs, README.md naming source, license, and SHA-256
  typecheck/                  @rasm/bench-typecheck, type-check counts of every library
  stylelint/, oxlint/, varaq/ one project per benchmarked product
  nx/                         hyperfine harness of the Nx graph, cache, and executors
  adobe/                      host harness through Atelier, metadata.host adobe
tests/support/typescript/bench/
  case.ts                     BenchmarkCase: registration with output capture and validation
  oracle.ts                   Oracle.scale: size-scaling assertion over registration rows
  sink.ts                     Sink: SHA-256 digest of the last output
  heap.ts                     HeapProfiler: allocation and retention per operation
  counters.ts                 Counters: instructions and P-core residency per operation
  environment.ts              BenchEnvironment: sampling profile, smoke switch, host record
  provider.ts                 BenchmarkProvider default export
```

Layout decisions against the alternatives:
- One project per category limits `nx affected -t bench` and each paired run to the categories a change reaches
- One `libraries` project depends on 30 packages, so any change reruns every category
- Per-library projects (the `tests/libs/typescript` shape) split shared corpora (`typography/corpus.ts`) from their consumers
- Hosts keep a top-level folder named for the host, as `rhino/`, `blender/`, and `metal/` do in other languages, so `adobe/` stays
- No `hosts/` level exists in any language
- Headless Adobe packages stay at `libraries/adobe/`, which removes the clash with `adobe/` that a top-level category project would create
- Products keep one project each, as `stylelint` and `nx` differ in dependencies, fixtures, and harness kind
- No `developer/` project exists, as it would hold product benchmarks beside a non-Vitest `nx` harness
- Harnesses outside Vitest (`nx`, `adobe`) declare `bench` in their manifest and call `BenchGate` from `cli.ts`
- Support modules sit in `@rasm/testing/bench/*`, so a category project holds benchmark files and fixtures alone

Ledger identities come from names, and renaming any level starts a new series. No baseline exists yet, so the moves above cost no history:
- Decoded names join the module path relative to the project, the test's full name, the group, and the bench name
- `describe` takes the package specifier (`'@rasm/vector'`)
- `it` names one operation family (`'SVG parse and analytic path measure'`)
- `bench` names take `<receiver>.<member> <size> <unit>` with the Rasm member, never the dependency it calls (`'region.union 1000 overlapping disks'`)
- Registrations of one family share a name prefix and differ in size alone, so `Oracle.scale` pairs smallest and largest

Code members take one spelling across projects:

| [INDEX] | [MEMBER]      | [NAME]                                  | [HOLDS]                                               |
| :-----: | :------------ | :-------------------------------------- | :---------------------------------------------------- |
|  [01]   | Size axis     | `const SIZES = Array.make(50, 1000)`    | Sizes of one family, smallest first, a decade apart   |
|  [02]   | Fixture       | `<subject>(size)`, built outside `work` | Input of one size (`plan(rooms)`, `diskField(count)`) |
|  [03]   | Measured call | `work`                                  | One public operation over the fixture                 |
|  [04]   | Oracle        | `validate`                              | Assertion on the output of the last measured call     |
|  [05]   | Digest        | `fingerprint`                           | Projection of the output the sink hashes              |
|  [06]   | Rows          | `rows`                                  | Registrations per size, passed to `Oracle.scale`      |

## [03]-[WORKLOADS]

Benchmarks measure public Rasm operations over inputs shaped like production data:
- Each `work` calls a Rasm export, and a case timing a dependency alone is deleted, as the DuckDB driver cases were
- `harfbuzzjs` and `icu` resolve to `@rasm/harfbuzz` and `@rasm/icu` through the catalog, so their cases measure Rasm's WASM builds
- Fixtures come from pinned corpora under `fixtures/` (stylesheets, Material Symbols, packaged fonts, ICC profiles) or domain-shaped generators
- Corpora read from the live tree (`git ls-files`) change with every commit, so a refresh copies them into `fixtures/` and starts a new series
- Generators draw from the `random` fixture with `seed: 'bench'`, split per input with `random.fork(<label>)`, never `Math.random`
- Each family runs at least 2 sizes a decade apart, and `Oracle.scale` fails a run growing less than the family's ratio, 2 by default
- Regimes that change an algorithm's path (Latin against Nastaliq shaping, holes against no holes) take separate families

Results stay observable so V8 keeps the work:
- `BenchmarkCase` stores each `work` result in one preallocated slot, and `afterAll` validates the last one and hands its fingerprint to `Sink`
- Slots hold the raw value, as wrapping each result in `Option.some` allocates per call and enters `alloc_bytes`
- Provider runs one call before sampling and one after, and fails a benchmark whose output digest changed
- Executor compares digests across rounds, so an operation returning different output per process fails
- Inputs live in closures built at registration, never literals V8 folds, and cheap pure operations rotate through a precomputed input array

Provider batches short operations so every sample spans at least 100 µs:
- Batch size `k` is the power of ten that first passes 100 µs, measured from one calibration call, and latency samples divide by `k`
- Paired runs calibrate on the merge base and reuse its `k` on head, as V8 compiles a loop differently per batch size
- `classifyTimerSaturation` over the batched samples refuses a benchmark, so no family needs a batch count in its name

Setup stays outside the measured call:
- Layers build once per `it` through `Layer.build` inside `Effect.scoped`, and `work` runs programs with `Effect.runPromiseWith(context)`
- WASM modules, fonts, and database connections load in the `it` body, and per-call state resets in `beforeEach`
- Cold starts run in a fresh worker or child process that measures its own load and returns `{ overriddenDuration }`, so process startup stays out
- Projects load modules natively (`experimental.viteModuleRunner: false`), as Vite's module runner reads each export through a getter

Sampling uses `BenchEnvironment.profile()`: at least 250 ms and 25 iterations per task after 8 warmup iterations and 100 ms, and 1 iteration with no warmup under `BENCH_SMOKE=1`. Runs pass `--expose-gc`, `--hash-seed=1`, and `--random-seed=1` to Node, as V8 seeds string hashing, `Math.random`, and heap-profile sampling per process otherwise.

Noise sources and their control:

| [INDEX] | [SOURCE]                         | [HOST]        | [CONTROL]                                                         |
| :-----: | :------------------------------- | :------------ | :---------------------------------------------------------------- |
|  [01]   | Warmup garbage in early samples  | Any           | Provider `setup` collects garbage when `mode` is `'run'`          |
|  [02]   | JIT tiering mid-run              | Any           | Warmup iterations, fresh-process rounds                           |
|  [03]   | Efficiency-core scheduling       | Apple silicon | Refusal below 98% P-core residency, runner job at interactive QoS |
|  [04]   | Thermal and frequency scaling    | Mac and Linux | `instructions` beside latency, `noiseFloorNs`, P90 tail test      |
|  [05]   | Shared vCPUs and neighbors       | Linux runners | Smoke and exact counts there, timing on the owned Mac             |
|  [06]   | V8 compile cache across rounds   | Linux         | `NODE_DISABLE_COMPILE_CACHE=1` in benchmark `test.env`            |
|  [07]   | Coarse `performance.now()`       | Chromium      | Batches of a millisecond or longer per sample                     |
|  [08]   | Event loop work from other tests | Any           | `fileParallelism: false`, `maxWorkers: 1`                         |

## [04]-[MEASUREMENTS]

Provider measures each registration in separate passes, so no profiler runs while tinybench samples:
1. Timing through tinybench, with `latency_ns` from its retained samples
2. Counter batch reading `resourceUsage` before and after, giving `instructions` and P-core residency
3. Heap batch under `startHeapProfile` with `sampleInterval: 1`, `forceGC`, and objects collected by minor and major GC included

| [INDEX] | [METRIC]               | [SOURCE]                                                 | [UNIT]  | [BUDGET]         |
| :-----: | :--------------------- | :------------------------------------------------------- | :------ | :--------------- |
|  [01]   | `latency_ns`           | Tinybench samples divided by `k`                         | `ns`    | `latency`        |
|  [02]   | `instructions`         | `ri_instructions` delta per operation, one per batch     | `count` | `instructions`   |
|  [03]   | `alloc_bytes`          | Sum of heap-profile sample sizes per operation           | `bytes` | `ceiling`        |
|  [04]   | `alloc_count`          | Heap-profile sample count per operation                  | `count` | `ceiling`        |
|  [05]   | `live_bytes`           | Live samples after forced GC, slope across 2 batch sizes | `bytes` | `zero-tolerance` |
|  [06]   | `external_live_bytes`  | `external_memory` growth after forced GC per operation   | `bytes` | `ceiling`        |
|  [07]   | `time_wall_clock`      | `hyperfine` per process                                  | `s`     | `latency`        |
|  [08]   | `memory_peak_resident` | `hyperfine` per process                                  | `bytes` | `ceiling`        |
|  [09]   | `type_instantiations`  | `tsc --extendedDiagnostics` `Instantiations`             | `count` | `instructions`   |
|  [10]   | `type_count`           | `tsc --extendedDiagnostics` `Types`                      | `count` | `instructions`   |

Measurement rules:
- `sampleInterval: 1` samples every allocation, so per-operation bytes and counts repeat exactly after the first batch
- Heap batches call `fn` in a plain loop, as an Effect loop around each call allocates and those bytes join the operation's
- `sampleInterval` default of 512 KiB samples nothing below a megabyte
- Each heap batch subtracts an empty registration measured the same way, the profiler's own floor
- `getHeapStatistics().total_allocated_bytes` stays unused, as each reading pair adds allocation-buffer bias of hundreds of kilobytes
- `used_heap_size` deltas stay unused, as `isLive` samples after `forceGC` give retention with its allocation sites
- Typed array and `Buffer` contents sit outside the V8 heap, so `external_memory` carries them
- `instructions` count every thread, and V8 tiering moves them by tens of percent, so they gate across rounds, never one sample
- `proc_pid_rusage` exists on macOS alone, so Linux suites carry no `instructions` series
- P-core residency is `ri_pinstructions / ri_instructions` over timing, written as `host.pCoreRatio`, refused below 0.98 as in Blender
- Type-check counts repeat exactly only with a fresh `--tsBuildInfoFile`, as a composite project otherwise reuses its build info and checks nothing
- `Memory allocs` and `Check time` from `tsc` vary between runs and stay out of gated metrics
- Browser benchmarks write `Performance.getMetrics` layout, style, and script durations from `cdp()` into test meta
- Rasm TypeScript holds no WebGPU code, and GPU timing stays with the Swift and Metal benchmarks
- Metric names follow `Suite.inferPolarity`, where `bytes`, `alloc`, and `count` read lower
- Throughput stays out of `Suite` metrics, as tinybench derives it per sample from latency

## [05]-[INTEGRATION]

`@rasm/nx-vitest` infers `bench` on any project holding `*.bench.ts`, with executor `@rasm/nx-vitest:bench`, `cache: false`, `parallelism: false`, and tag `bench:headless`, or `bench:host` where `metadata.host` is set:

| [INDEX] | [RUN]                                | [EFFECT]                                                        | [RECORDS]                     |
| :-----: | :----------------------------------- | :-------------------------------------------------------------- | :---------------------------- |
|  [01]   | `nx bench <project>`                 | 3 fresh-process rounds, merged and compared with the baseline   | Gated comparison, ledger rows |
|  [02]   | `-c smoke`                           | 1 round under `BENCH_SMOKE=1`, each case once with its oracle   | Nothing                       |
|  [03]   | `-c update`                          | Measured suite recorded after ratchet checks against `HEAD`     | Baseline                      |
|  [04]   | `-c update --forceBaselineReset`     | Baseline update without the ratchet                             | Baseline                      |
|  [05]   | `nx bench <project> -c smoke -- <f>` | Filtered run, refused outside smoke while `baselinesDir` is set | Nothing                       |
|  [06]   | `-c paired`                          | Merge-base and head rounds alternating in fresh processes       | Ledger rows                   |

Paired configuration, new in `products/developer/nx/vitest/executors/bench/`:
- Merge base checks out as a detached worktree under `.cache/bench/<sha>` and installs with `pnpm install --frozen-lockfile --offline`
- Linking the head tree's `node_modules` into the worktree is refused, as pnpm's relative workspace links resolve back into head sources
- Rounds run in ABBA order (base then head, then head then base) for at least 5 pairs, so drift cancels within each pair
- Each side merges through `mergeRounds`, and `gate.compare(base, head)` writes ledger rows and no baseline
- Paired rounds take a paired test on per-pair deltas (Wilcoxon signed-rank), as the `rust.md` paired rule states for the shared `Policy`

Raw samples reach the ledger through one path:
- Provider writes `{ host, benchmarks: { <name>: { digest, metrics } } }` into `test.meta`, and Vitest returns tinybench results with samples
- `decodeBenchmarks` reads each `TestCase`, converts latency samples from milliseconds to nanoseconds, and merges provider metrics by name
- `decodeBenchmarks` drops `throughput_ops`, as `ops/s` escapes the 500 ns floor and repeats the latency p-value in the adjusted family
- `mergeRounds` pools samples per metric and keeps each round's series, refusing rounds with different coverage, digest, unit, or budget
- `BenchGate` writes the `Suite` (`ecosystem: typescript`, `suite: <project>`) to `outputDir`, compares it with the baseline, and appends ledger rows
- Ledger rows hold `DecisionRow` columns, `decision` reading `keep`, `revert`, or `unchanged` and `notes` the regression reason
- Vitest's `writeResult` and `bench.from()` baselines stay unused, as the ledger holds the one baseline
- Harnesses outside Vitest build the same `Suite` from their own samples and call `BenchGate.open(...).check`

`Policy` applies each metric's budget, with Vitest executor defaults `alpha: 0.05`, `minDeltaRatio: 0.05`, `noiseFloorNs: 500`, `tailRatio: 0.1`, and `allocTolerance: 0.05`:

| [INDEX] | [BUDGET]         | [METRICS]                             | [REGRESSION]                                                              |
| :-----: | :--------------- | :------------------------------------ | :------------------------------------------------------------------------ |
|  [01]   | `latency`        | `latency_ns`, `time_wall_clock`       | Round bootstrap below `alpha`, median shift of 5% and 500 ns, or P90 tail |
|  [02]   | `instructions`   | `instructions`, type-check counts     | Median shift of `instructionMinDeltaRatio`, one sample deciding for `tsc` |
|  [03]   | `ceiling`        | `alloc_*`, `external_live_bytes`, RSS | Median above baseline by `allocTolerance` and `allocToleranceBytes`       |
|  [04]   | `zero-tolerance` | `live_bytes`                          | Any rise in the maximum                                                   |

Benjamini-Hochberg adjustment applies once a suite holds 10 timed metrics, and a round bootstrap replaces the rank test when samples arrive in rounds. Baseline updates refuse a looser baseline than `HEAD` holds unless forced. `nx/cli.ts` and `adobe/cli.ts` each restate one `THRESHOLDS` literal (`minDeltaRatio: 0.08`, `noiseFloorNs: 1_000_000`, `allocToleranceBytes: 4_194_304`), which moves into the shared `@rasm/testing/bench/cli` helper.

Gate state the rebuild changes:
- `tests/benchmarks/baselines/` does not exist and the ledger holds its header alone, so no TypeScript run gates today
- `BenchGate.check` records a baseline wherever none exists, and changes to record under `-c update` on the owned runner alone
- CI runs no `bench` target today, and the lanes below add them

CI lanes and hosts:
- TypeScript test lane on Linux runs `bench -c smoke` on affected `bench:headless` projects, so every case loads, runs once, and passes its oracle
- Same lane runs `nx bench @rasm/bench-typecheck`, as type-check counts are exact on shared runners
- Self-hosted macOS arm64 runner (`[self-hosted, macOS, ARM64]`) runs gated `bench` on `main`, as baselines are per `<platform>-<arch>`
- Pull requests changing a library run `-c paired` on that runner, the one timing comparison free of drift
- Projects tagged `bench:host` build and type-check in the host-tests workflow and measure on their host alone
- Hosted-runner wall time never gates, as a neighbor's load moves it past `minDeltaRatio`

## [06]-[PATTERNS]

One family registers each size through `BenchmarkCase` and asserts scaling through `Oracle.scale`. `plan(rooms)` stands for a fixture generator of the file:

```ts
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Path } from '@rasm/vector/path';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

describe('@rasm/vector', () => {
    it('SVG parse and analytic path measure', async ({ bench }) => {
        const unit = PathMeasure.of(Schema.decodeSync(Path.Svg)(plan(1))).length;
        const rows = Array.map(Array.make(50, 500), (rooms) => {
            const source = plan(rooms);
            return [
                BenchmarkCase.sync(bench, `path.svg-parse+measure ${rooms} rooms`, {
                    work: () => PathMeasure.of(Schema.decodeSync(Path.Svg)(source)).length,
                    validate: (length) => assert.closeTo(length, unit * rooms, 1e-5),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
```

Effect services build once per `it`, and each call runs against the built context. `Store`, `fixture`, and `SIZES` stand for the file's service, generator, and size axis:

```ts
it('store writes across row counts', ({ bench }) =>
    Effect.gen(function* () {
        const run = Effect.runPromiseWith(yield* Layer.build(Store.layer));
        const rows = Array.map(SIZES, (count) => {
            const input = fixture(count);
            return [
                BenchmarkCase.async(bench, `store.put ${count} rows`, {
                    work: () => run(Store.use((store) => store.put(input))),
                    validate: (written) => assert.strictEqual(written, count),
                }),
            ];
        });
        yield* Effect.promise(() => Oracle.scale(bench, rows));
    }).pipe(Effect.scoped, Effect.runPromise),
);
```

Heap batches read one exact profile for churn and retention. `run` and `ops` stand for the plain loop over `fn` and its operation count:

```ts
import { startHeapProfile } from 'node:v8';
import { Array, Number, Schema, Struct } from 'effect';

const Profile = Schema.fromJsonString(Schema.Struct({ samples: Schema.Array(Schema.Struct({ size: Schema.Finite, isLive: Schema.Boolean })) }));

const allocations = (run: () => void, ops: number) => {
    using profile = startHeapProfile({ sampleInterval: 1, forceGC: true, includeObjectsCollectedByMajorGC: true, includeObjectsCollectedByMinorGC: true });
    run();
    const { samples } = Schema.decodeSync(Profile)(profile.stop());
    const bytes = (held: typeof samples) => Number.sumAll(Array.map(held, Struct.get('size')));
    return { alloc_bytes: bytes(samples) / ops, alloc_count: samples.length / ops, live: bytes(Array.filter(samples, Struct.get('isLive'))) };
};
```

Anti-patterns and their fix:

| [INDEX] | [ANTI_PATTERN]                                                     | [FIX]                                                |
| :-----: | :----------------------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | One size per operation                                             | `SIZES` a decade apart and `Oracle.scale`            |
|  [02]   | Benchmark of a getter, constant, or one-line wrapper               | Operation a caller waits on, at a size callers reach |
|  [03]   | Result discarded or folded into a local                            | `BenchmarkCase` with `validate` and `fingerprint`    |
|  [04]   | `Effect.runPromise(program.pipe(Effect.provide(layer)))` in `work` | `Layer.build` once, `Effect.runPromiseWith(context)` |
|  [05]   | Fixture built inside `work`                                        | Fixture built at registration, reset in `beforeEach` |
|  [06]   | `Math.random` or `Date.now` inputs                                 | `random.fork(<label>)` from the test context         |
|  [07]   | Packages sharing one file (`ui-and-extension.bench.ts`)            | One file per package                                 |
|  [08]   | Cold start timed with process spawn (`execFileSync` per call)      | Child measuring its own load, `overriddenDuration`   |
|  [09]   | Dependency timed alone (`woff2Decode`, `createQpdf`, DuckDB)       | Rasm operation that calls it, or deletion            |
|  [10]   | Corpus from `git ls-files` with its count in the name              | Pinned `fixtures/` snapshot with a SHA-256 manifest  |
|  [11]   | Batch count in the name (`10k bbox queries`)                       | Provider batching, operation named once              |
|  [12]   | `toBeFasterThan` against another library as a gate                 | Ledger baseline of Rasm's own operation              |

## [07]-[TARGETS]

Each row is one family in `tests/benchmarks/typescript/<project>/<file>.bench.ts`, running at each listed size with every metric of section [04]. Symbols name the current public member, and families already measured keep their oracle when they move.

Rebuild steps, from reading every file against its package:
- `libraries/<category>/` folders become projects `@rasm/bench-<category>` with their own manifest, `tsconfig.json`, and `vitest.config.ts`
- `web/ui-and-extension.bench.ts` splits into `web/ui`, `graphics/color` (`Material.glass`, `ColorScheme`), `data/search`, and the `varaq` project
- `data/search-format.bench.ts` splits into `data/search.bench.ts` and `data/format.bench.ts`
- `typography/shaping.bench.ts` splits into `harfbuzz`, `icu`, and `typesetting` files, and `composition.bench.ts` joins `typesetting.bench.ts`
- `woff2 decode` (`woff-lib` alone) moves to `Face` loading in `typesetting`, and `qpdf.check` (`createQpdf` alone) to `Validation`
- `adobe/*` files take package names (`acrobat`, `extendscript`, `object-model`, `photoshop`, `indesign`, `illustrator`)
- ASE and ACO codecs join `graphics/color` as `Palette` members
- `stylelint` reads a pinned `fixtures/` copy of repository stylesheets, and its cold import measures inside the child
- `case.ts` holds a raw slot, `heap.ts` reads one `sampleInterval: 1` profile, and `counters.ts` reads `@rasm/darwin/processes`
- `provider.config.ts` becomes `provider.ts`, batches to 100 µs, collects garbage after warmup, and refuses saturated or E-core timing
- `decodeBenchmarks` drops `throughput_ops`, and the Vitest executor gains the `paired` configuration
- `vitestConfig.benchmark` sets `NODE_DISABLE_COMPILE_CACHE=1` and gains a Chromium partition matching `*.browser.bench.ts`

### [07.1]-[GRAPHICS]

| [INDEX] | [FILE]        | [SYMBOL]                                                 | [SIZES]                  | [MEASURES]                         |
| :-----: | :------------ | :------------------------------------------------------- | :----------------------- | :--------------------------------- |
|  [01]   | `vector`      | `path.bounds`, `path.transform`, `path.flatten`          | 400-edge, 500-room paths | Curve walk and flattening          |
|  [02]   | `vector`      | `Path.Svg` decode, `PathMeasure.of`                      | 50 / 500 rooms           | SVG grammar, analytic arc length   |
|  [03]   | `vector`      | `Region.unionAll`, `region.combine`                      | 50 / 1,000 disks         | Curve-preserving boolean sweep     |
|  [04]   | `vector`      | `stroke.outline`                                         | 50 / 1,000 contours      | Offset curves with round joins     |
|  [05]   | `vector`      | `region.resolve`, `region.minkowski`, `Triangulation.of` | 5 / 50 holes             | Fill rules, sums, triangle output  |
|  [06]   | `vector`      | `SpatialIndex.of`, `index.search`, `MedialAxis.of`       | 500 / 10,000 boxes       | Hilbert packing and box queries    |
|  [07]   | `color`       | `Raster`, `Lut.apply`, `Lut.build`                       | 256² / 2048² pixels      | Per-pixel typed-array kernels      |
|  [08]   | `color`       | `IccProfile`, `IccTransform` proof                       | Display P3, FOGRA39      | Profile parse and transform        |
|  [09]   | `color`       | `GamutBoundary` surface, `Pigment.recipe`                | 1k / 10k queries         | Gamut search and spectral fitting  |
|  [10]   | `color`       | `Material.glass`, `ColorScheme` derivation               | 1 / 12 schemes           | Contrast solver iterations         |
|  [11]   | `color`       | `Palette` ASE and ACO encode and decode                  | 10 / 1,000 swatches      | Binary swatch codecs               |
|  [12]   | `iconography` | `Master.optimize`, `SpriteSheet`, ICO, ICNS              | 50 / 1,000 symbols       | SVG optimization and raster output |

### [07.2]-[TYPOGRAPHY]

| [INDEX] | [FILE]        | [SYMBOL]                                           | [SIZES]              | [MEASURES]                        |
| :-----: | :------------ | :------------------------------------------------- | :------------------- | :-------------------------------- |
|  [01]   | `harfbuzz`    | `@rasm/harfbuzz` module load in a worker           | Cold, 1 load         | WASM compile and instantiate      |
|  [02]   | `harfbuzz`    | Shaping Latin, Naskh, and Nastaliq in warm buffers | 100 / 20,000 chars   | Rasm HarfBuzz build glyph runs    |
|  [03]   | `icu`         | Segmentation, bidi reordering, Turkish case        | 100 / 20,000 chars   | Rasm ICU4X build over baked data  |
|  [04]   | `typesetting` | `ShapedText` through `FontStack` and `Variations`  | 100 / 20,000 chars   | Mixed bidi runs with fallback     |
|  [05]   | `typesetting` | `Paragraph` build and compose per breaking mode    | 10 / 200 paragraphs  | Knuth-Plass breaks, justification |
|  [06]   | `typesetting` | `OpticalKerning`, `FontStack` fallback             | 10 / 200 glyph pairs | Outline sampling and run split    |
|  [07]   | `typesetting` | `Face` load from WOFF2, `Subset` pin and encode    | 1 / 4 faces          | Decode, glyph closure, WOFF2 out  |
|  [08]   | `typesetting` | `Outline.text`                                     | Display text         | Glyph outlines to curve paths     |

### [07.3]-[DOCUMENTS]

| [INDEX] | [FILE]         | [SYMBOL]                                       | [SIZES]            | [MEASURES]                           |
| :-----: | :------------- | :--------------------------------------------- | :----------------- | :----------------------------------- |
|  [01]   | `pdf-content`  | `Text` and `Inspection` over content streams   | 1 / 50 pages       | Operator parsing, painted inventory  |
|  [02]   | `pdf-content`  | `Structure` tagged tree build                  | 100 / 10,000 nodes | Marked-content and object references |
|  [03]   | `pdf-assembly` | `Imposition` booklet, `Assembly` linearization | 8 / 64 pages       | Page tree rewrite and stream copy    |
|  [04]   | `pdf-assembly` | `Signatures` PAdES B-B, `Kura` PDF/A-2b        | 1 / 50 pages       | Hashing, CMS build, conversion       |
|  [05]   | `pdf-assembly` | `Validation` check                             | 16 / 128 pages     | Structure check through Rasm         |

### [07.4]-[DATA]

| [INDEX] | [FILE]     | [SYMBOL]                                | [SIZES]                | [MEASURES]                               |
| :-----: | :--------- | :-------------------------------------- | :--------------------- | :--------------------------------------- |
|  [01]   | `database` | `Catalog.plan` over SQLite and PGlite   | 20 / 500 tables        | Live DDL read and index migration plan   |
|  [02]   | `database` | `Table.select` on PGlite                | 10k / 100k rows        | Statement compile, index path, decode    |
|  [03]   | `search`   | `Query` index, rank, and highlight      | 10k / 100k identifiers | Unicode folding, typo tolerance, ranking |
|  [04]   | `search`   | `Query.default.fields`, `Grammar.parse` | 50 / 500 records       | Field extraction and query grammar       |
|  [05]   | `format`   | `Format` numbers, `Digits` rewriting    | 5k / 50k values        | `Intl` formatting and digit rewriting    |
|  [06]   | `quran`    | `Corpus.decode`, selection render       | 1 surah / full corpus  | Row decode and annotation merge          |

### [07.5]-[NETWORK]

| [INDEX] | [FILE] | [SYMBOL]                                       | [SIZES]                     | [MEASURES]                            |
| :-----: | :----- | :--------------------------------------------- | :-------------------------- | :------------------------------------ |
|  [01]   | `ssh`  | `Sftp` read and write over a loopback `Mux`    | 64 KiB / 64 MiB files       | Packet framing, request pipeline      |
|  [02]   | `http` | `MessageSignature.sign`, `verify` with digest  | 1 KiB / 1 MiB bodies        | RFC 9421 base string, digest, keys    |
|  [03]   | `http` | `EventSource.parse`                            | 1k / 100k events            | SSE chunk splitting across boundaries |
|  [04]   | `rpc`  | `Duplex` request round trip over a socket pair | 1 / 64 concurrent, 1k calls | Envelope encode, dispatch, decode     |

### [07.6]-[MESSAGING]

| [INDEX] | [FILE]            | [SYMBOL]                                              | [SIZES]              | [MEASURES]                        |
| :-----: | :---------------- | :---------------------------------------------------- | :------------------- | :-------------------------------- |
|  [01]   | `cloudevents`     | `JsonFormat`, `ProtobufFormat` event and batch codecs | 1 / 1,000 events     | Structured-mode encode and decode |
|  [02]   | `cloudevents`     | `JsonFormat.decodeStream`                             | 1k / 100k events     | Streaming JSON array decode       |
|  [03]   | `schema-registry` | `Framing.encodeConfluent`, `decodeConfluent`          | 1k / 100k records    | Wire header and message indexes   |
|  [04]   | `schema-registry` | `AvroFormat`, `ProtobufFormat` codecs                 | 1k / 100k records    | Schema-bound record codecs        |
|  [05]   | `webhooks`        | `receiver.verify` per scheme (HMAC, Ed25519)          | 1 KiB / 1 MiB bodies | Signature check and replay window |

### [07.7]-[OBSERVABILITY_AND_SYSTEM]

| [INDEX] | [FILE]      | [SYMBOL]                                     | [SIZES]            | [MEASURES]                          |
| :-----: | :---------- | :------------------------------------------- | :----------------- | :---------------------------------- |
|  [01]   | `telemetry` | OTLP `http/protobuf` and `http/json` export  | 100 / 10,000 spans | Serialization per batch             |
|  [02]   | `telemetry` | `RotatingFile` log writes                    | 10k / 1M records   | Write path, rotation                |
|  [03]   | `shell`     | `Shell` parse, index, and expand             | 10 / 1,000 lines   | WASM AST and invocation analysis    |
|  [04]   | `shell`     | `Expansion.expand`                           | 100 / 10,000 words | Brace, parameter, and key expansion |
|  [05]   | `tui`       | `List` filter, `State.place`, `State.scroll` | 1k / 100k items    | Ranking and virtualized placement   |

### [07.8]-[WEB_MACOS_AND_AI]

| [INDEX] | [FILE]                | [SYMBOL]                                  | [SIZES]                 | [MEASURES]                       |
| :-----: | :-------------------- | :---------------------------------------- | :---------------------- | :------------------------------- |
|  [01]   | `web/ui`              | `Theme.default` CSS and shadow CSS        | Fresh and memoized      | Token output and memoization     |
|  [02]   | `web/ui`              | `FocusStrip.Layout`, `FocusStrip.place`   | 10 / 1,000 items        | Layout solve                     |
|  [03]   | `web/ui.browser`      | Collection mount and update in Chromium   | 100 / 10,000 rows       | Script, style, layout per frame  |
|  [04]   | `web/media`           | `Placeholder` thumbhash encode and decode | 64² / 1024² images      | Pixel reduction and hash         |
|  [05]   | `macos/automation`    | `InterfaceMap` observation and pairing    | 100 / 10,000 controls   | Tree diff and positional pairing |
|  [06]   | `ai/automation-tools` | `InterfaceIndex.locate`, `recall`         | 100 / 10,000 elements   | Tree walk and locator lookup     |
|  [07]   | `ai/mcp`              | Tool call through the in-memory server    | 1 / 64 concurrent calls | JSON-RPC dispatch and encoding   |

### [07.9]-[ADOBE]

| [INDEX] | [FILE]         | [SYMBOL]                                         | [SIZES]             | [MEASURES]                            |
| :-----: | :------------- | :----------------------------------------------- | :------------------ | :------------------------------------ |
|  [01]   | `object-model` | `Containment` reference and resolve, `encode`    | 10 / 1,000 nodes    | Path resolution and ES5 normalization |
|  [02]   | `extendscript` | `ExtendScript` lowering, `bundleScript`          | 1 / 100 KiB scripts | Transform passes and injection        |
|  [03]   | `acrobat`      | CARO membrane wrap, marshal, and warm read       | 10 / 500 fields     | Proxy traversal and reply marshaling  |
|  [04]   | `photoshop`    | `readPhotoshopShortcuts` over `.psp` and 8BPF    | 10 / 1,000 tools    | Binary descriptor decode              |
|  [05]   | `indesign`     | `readInDesignShortcuts` over `.indk`             | 10 / 1,000 entries  | XML shortcut decode                   |
|  [06]   | `illustrator`  | `readIllustratorShortcuts` over prefs and `.kys` | 10 / 1,000 tools    | Escaped dictionary decode             |

### [07.10]-[PRODUCTS_AND_HOSTS]

| [INDEX] | [PROJECT]   | [SYMBOL]                                            | [SIZES]                       | [MEASURES]                        |
| :-----: | :---------- | :-------------------------------------------------- | :---------------------------- | :-------------------------------- |
|  [01]   | `stylelint` | Cold import, modern preset, each rule alone         | Pinned sheets, 500-rule sheet | Rule visitors over real CSS       |
|  [02]   | `oxlint`    | `oxlint --threads=1` with each JS plugin rule alone | Pinned TypeScript sources     | Rule visitor cost above no plugin |
|  [03]   | `varaq`     | `Rank.recent`, `Rank.search`                        | 10 / 1,000 tabs               | Ranking over tab records          |
|  [04]   | `typecheck` | `tsc --extendedDiagnostics` per library             | Every `libs/typescript` root  | Instantiations and types          |
|  [05]   | `nx`        | Graph, cache, batch executors, conformance          | This workspace                | Process time, RSS, instructions   |
|  [06]   | `adobe`     | Photoshop, InDesign, Illustrator, Acrobat           | Host documents                | Host round trips through Atelier  |

## [08]-[SOURCES]

- `vitest@5.2.0-beta.2` `dist/chunks/config.d.*.d.ts` and `index.*.js`: `BenchmarkProvider`, `RandomSource`, `toBeSlowerThan`, compile cache
- `tinybench@6.2.5` `dist/index.d.ts`: `BenchOptions`, `FnReturnedObject`, `classifyTimerSaturation`, `calibrateTimerOverhead`
- Node `doc/api/v8.md`, `doc/api/bench.md`, `doc/api/ffi.md`: `startHeapProfile` options and `isLive`, `doNotOptimize`, `dlopen`
- `CodSpeedHQ/codspeed-node` `packages/core/src/introspection.ts`: analysis-mode V8 flags
- `Effect-TS/effect` `packages/effect/runtimeperf/` (`compare.mts`, `stats.mts`, `config.json`): ABBA rounds, paired log ratios, shared batch size
- `oxc-project/oxc` `napi/parser/bench.bench.js`, `packages/codegen/bench.bench.ts`: Vitest 5 benchmarks over pinned real files
- `nodejs/node` `benchmark/compare.js`: fresh child per configuration, alternating binaries
- `biomejs/benchmark-fixtures`, `colinhacks/zod` `packages/bench/`, `TanStack/router` `benchmarks/`: corpora, retained heap, series identity
- Rasm `products/developer/nx/vitest/executors/bench/`, `libs/typescript/developer/nx/benchmark/`, `tests/support/typescript/bench/`
