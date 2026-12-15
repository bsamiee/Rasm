# [TYPESCRIPT_BENCHMARKS]

Guide to TypeScript benchmarks under `tests/benchmarks/typescript/`: packages, layout, workloads, measurements, Nx integration, and patterns.

## [01]-[PACKAGES]

Vitest registers and reports benchmarks, and Rasm's provider measures them:

| [INDEX] | [PACKAGE]                | [ROLE]                    | [MEMBERS]                                                                 |
| :-----: | :----------------------- | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | `vitest`                 | Registration and oracles  | `bench` fixture, `bench.compare`, `toBeSlowerThan`, `benchmark.provider`  |
|  [02]   | `tinybench`              | Timing engine in provider | `Bench`, automatic host timestamps, `classifyTimerSaturation`             |
|  [03]   | `node:v8`                | Heap measurement          | `startHeapProfile`, `getHeapStatistics().external_memory`                 |
|  [04]   | `@rasm/darwin/processes` | Hardware counters         | `resourceUsage` over `proc_pid_rusage(RUSAGE_INFO_V6)` through `node:ffi` |
|  [05]   | `hyperfine`              | Whole-process harnesses   | `--metrics`, `--export-json`                                              |
|  [06]   | `@typescript/native`     | Type-check cost           | `tsc --extendedDiagnostics` with a fresh `--tsBuildInfoFile`              |
|  [07]   | `effect`                 | Programs under measure    | `Layer.build`, `Effect.runPromiseWith`, `Effect.runSyncWith`              |

Vitest runs `bench(name, options, fn)` registrations inside an `it` body and hands each group to the module named by `benchmark.provider`, which returns one tinybench-shaped `BenchResult` per registration. `BenchmarkProvider` is experimental, and it is the one seam that adds counters, allocation profiles, output digests, and host facts to every result. `toBeSlowerThan(other, { delta })` passes when mean latency exceeds `other.latency.mean * (1 + delta)`, a mean comparison with no test.

Tinybench samples until both `time` and `iterations` are met, subtracts a calibrated timer overhead per sample, and exports `classifyTimerSaturation` (`zero-dominated`, `low-distinct`, `zero-mad`) for a provider to call on its samples. `setup(task, mode)` runs before warmup with `'warmup'` and before sampling with `'run'`, and a function returning `{ overriddenDuration }` reports a duration measured elsewhere.

Rejected packages:

| [INDEX] | [PACKAGE]                  | [REASON]                                                                             |
| :-----: | :------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Vitest's built-in provider | Records latency alone, with no counter, allocation profile, digest, or host record   |
|  [02]   | `node:bench`               | Fixed `samples` count and per-sample `rate`, behind `--experimental-bench`           |
|  [03]   | `mitata`                   | Own runner outside Vitest, unmaintained, counters need root on macOS                 |
|  [04]   | `@codspeed/vitest-plugin`  | Replaces the provider, and its analysis mode counts code V8 never runs in production |
|  [05]   | `benchmark`, `benny`       | Archived or unmaintained                                                             |

`node:bench` adds nothing the provider lacks: its `doNotOptimize` stores the value in a module array, the same escape `BenchmarkCase` makes, and `gc: 'once'` is the provider's `setup` collection. CodSpeed's analysis mode starts Node with `--no-opt --no-maglev --always-sparkplug --predictable`, so its instruction counts describe Sparkplug code, and `proc_pid_rusage` already gives instructions of optimized code on macOS without root.

## [02]-[LAYOUT]

Each library category holds one benchmark project, and hosts and products keep their own projects beside `libraries/`:

```text
tests/benchmarks/typescript/
  vitest.config.ts            Discovers suites and selects the macOS provider when available
  libraries/<category>/       @rasm/bench-<category>, one project per libs/typescript/<category>
    package.json              devDependencies on the category's packages alone
    tsconfig.json
    <package>.bench.ts        benchmarks of one package (vector.bench.ts for @rasm/vector)
    <package>-<module>.bench.ts  one module of a package spanning regimes (pdf-content.bench.ts)
    <concept>.ts              fixture generator or corpus shared by the category's files (corpus.ts)
    <concept>.worker.ts       worker entry a cold-start benchmark spawns
    fixtures/                 pinned inputs, README.md naming source, license, and SHA-256
  typecheck/                  @rasm/bench-typecheck, compiler counts for concrete library programs
  <product>/                  @rasm/bench-<product>, one project per benchmarked product (nx/ a hyperfine harness)
  atelier/                    @rasm/bench-atelier, Adobe host benchmarks with metadata.host set to adobe
tests/support/typescript/bench/  @rasm/bench, the harness every benchmark project imports
  vitest.ts                   benchConfig: Node and Chromium benchmark projects over @rasm/testing/vitest discovery
  case.ts                     BenchmarkCase: registration with output capture and validation
  oracle.ts                   Oracle.scale: size-scaling assertion over registration rows
  sink.ts                     Sink: captures the last output's fingerprint
  sampler.ts                  Sampler: tinybench profiles, measurement, batch calibration, and suite records
  heap.ts                     HeapProfiler: allocation and retention per operation
  environment.ts              BenchEnvironment: smoke switch, batch file, garbage collection, host record
  provider.ts                 Builds a BenchmarkProvider with an optional counter probe
  provider.config.ts          Portable Node provider
  browser-provider.ts         Chromium provider reading layout, style, and script durations over CDP
  cli.ts                      BenchCli: gate CLI for harnesses outside Vitest
  command.ts                  CommandSession: scratch folder, fixed env, oracle output
```

Layout rules:
- One project per category limits `nx affected -t bench` and each paired run to the categories a change reaches
- Shared configuration retains each package's root and benchmark IDs, so changes select each affected package independently
- `*.browser.bench.ts` files select a separate headless Chromium project with the browser provider, and Node excludes those files
- `libraries/macos/provider.config.ts` records instruction counts and performance-core ratio. Benchmark targets own its code generation dependencies
- Hosts keep a top-level folder named for the host, with no `hosts/` level, and headless packages of a host stay in their category
- Products keep one project each, as products differ in dependencies, fixtures, and harness kind
- Harnesses outside Vitest declare `bench` in their manifest and call `BenchGate` from `cli.ts`
- Support modules sit in `@rasm/bench/*`, so a category project holds benchmark files and fixtures alone

Series identities come from names, and renaming any level starts a new series:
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
- Each `work` calls a Rasm export, and a case timing a dependency alone has no row, as the dependency owns that cost
- Catalog aliases resolving a dependency name to a Rasm build (`harfbuzzjs` to `@rasm/harfbuzz`) make its cases Rasm operations
- Fixtures come from pinned corpora under `fixtures/` (stylesheets, Material Symbols, packaged fonts, ICC profiles) or domain-shaped generators
- Corpora read from the live tree (`git ls-files`) change with every commit, so a refresh copies them into `fixtures/` and starts a new series
- Benchmark config sets `seed: 'bench'`. Generators split the `random` fixture per input with `random.fork(<label>)`
- Each family runs at least 2 sizes a decade apart, and `Oracle.scale` fails a run growing less than the family's ratio, 2 by default
- Regimes that change an algorithm's path (Latin against Nastaliq shaping, holes against no holes) take separate families

Results stay observable so V8 keeps the work:
- `BenchmarkCase` stores each `work` result in one preallocated slot, and `afterAll` validates the last one and hands its fingerprint to `Sink`
- Slots hold the raw value, as wrapping each result in `Option.some` allocates per call and enters `alloc_bytes`
- Provider computes SHA-256 digests of the calibration output and the last measured output, and fails a benchmark whose digest changed
- Executor compares digests across rounds, so an operation returning different output per process fails
- Inputs live in closures built at registration, never literals V8 folds, and cheap pure operations rotate through a precomputed input array

Short operations batch against a 100 µs target in Node and 1 ms in Chromium.
- Batch size `k` is the power of ten selected from one calibration call. Latency samples divide by `k`
- Paired runs calibrate on the merge base and reuse its `k` on head, as V8 compiles a loop differently per batch size
- `classifyTimerSaturation` over the batched samples refuses a benchmark, so no family needs a batch count in its name

Setup stays outside the measured call:
- Layers build once per `it` through `Layer.build` inside `Effect.scoped`, and `work` runs programs with `Effect.runPromiseWith(context)`
- Load WASM modules, fonts, and connections in `it`. Reset with `beforeEach` and batch size 1 to exclude setup and cleanup from measurement
- Cold starts run in a fresh worker or child process that measures its own load and returns `{ overriddenDuration }`, so process startup stays out
- Node loads modules natively (`experimental.viteModuleRunner: false`), and Chromium loads its provider through Vitest's browser module runner

Measured tasks use at least 250 ms and 25 iterations after 8 warmup iterations and 100 ms. A task with per-call hooks uses the iteration counts alone, and `BENCH_SMOKE=1` takes one timed iteration with no warmup. Runs pass `--expose-gc`, `--hash-seed=1`, and `--random-seed=1` to Node, as V8 seeds string hashing, `Math.random`, and heap-profile sampling per process otherwise.

Noise sources and their control:

| [INDEX] | [SOURCE]                         | [HOST]        | [CONTROL]                                                 |
| :-----: | :------------------------------- | :------------ | :-------------------------------------------------------- |
|  [01]   | Warmup garbage in early samples  | Any           | Provider `setup` collects garbage when `mode` is `'run'`  |
|  [02]   | JIT tiering mid-run              | Any           | Warmup iterations, fresh-process rounds                   |
|  [03]   | Efficiency-core scheduling       | Apple silicon | `p_core_ratio` floor, runner job at interactive QoS       |
|  [04]   | Thermal and frequency scaling    | Mac and Linux | Timing in `paired` sessions alone                         |
|  [05]   | Shared vCPUs and neighbors       | Linux runners | Smoke and exact counts there, timing on owner's Mac       |
|  [06]   | V8 compile cache across rounds   | Linux         | `NODE_DISABLE_COMPILE_CACHE=1` in benchmark `test.env`    |
|  [07]   | Coarse `performance.now()`       | Chromium      | Batches of a millisecond or longer per sample             |
|  [08]   | Event loop work from other tests | Any           | Vitest benchmark groups run one worker and task at a time |

## [04]-[MEASUREMENTS]

Provider measures each registration in separate passes, so no profiler runs while tinybench samples:
1. Timing through tinybench, with `wall_ns` from its retained samples and `p_core_ratio` from `resourceUsage` around the pass
2. Counter batch reading `resourceUsage` before and after, giving `instructions`
3. Heap batch under `startHeapProfile` with `sampleInterval: 1`, `forceGC`, and objects collected by minor and major GC included

| [INDEX] | [METRIC]              | [SOURCE]                                               | [CLASS] |
| :-----: | :-------------------- | :----------------------------------------------------- | :------ |
|  [01]   | `wall_ns`             | Tinybench latency samples divided by `k`               | Timing  |
|  [02]   | `instructions`        | `ri_instructions` delta per operation, one per batch   | Sampled |
|  [03]   | `alloc_bytes`         | Sum of heap-profile sample sizes per operation         | Sampled |
|  [04]   | `alloc_count`         | Heap-profile sample count per operation                | Sampled |
|  [05]   | `live_bytes`          | Live samples after forced GC, net of the empty batch   | Sampled |
|  [06]   | `external_live_bytes` | `external_memory` growth after forced GC per operation | Sampled |
|  [07]   | `wall_ns`             | `hyperfine` `time_wall_clock` per process              | Timing  |
|  [08]   | `resident_peak_bytes` | `hyperfine` `memory_peak_resident` per process         | Sampled |
|  [09]   | `type_instantiations` | `tsc --extendedDiagnostics` `Instantiations`           | Exact   |
|  [10]   | `type_count`          | `tsc --extendedDiagnostics` `Types`                    | Exact   |
|  [11]   | `symbol_count`        | `tsc --extendedDiagnostics` `Symbols`                  | Exact   |

Measurement rules:
- `sampleInterval: 1` samples every allocation, and heap counts compare as sampled series, as V8 tiering moves per-operation allocation
- `live_bytes` compares its worst observation with no tolerance, as a median can hide one leak
- Heap batches call `fn` in a plain loop, as an Effect loop around each call allocates and those bytes join the operation's
- `sampleInterval` default of 512 KiB samples nothing below a megabyte
- Each heap batch subtracts an empty registration measured the same way, the profiler's own floor
- Retention subtracts measurements at distinct batch sizes. For isolated calls, take the larger of 2 samples with a fresh reset each time
- `getHeapStatistics().total_allocated_bytes` stays unused, as each reading pair adds allocation-buffer bias of hundreds of kilobytes
- `used_heap_size` deltas stay unused, as `isLive` samples after `forceGC` give retention with its allocation sites
- Typed array and `Buffer` contents sit outside the V8 heap, so `external_memory` holds them
- `instructions` count every thread, and V8 tiering moves them by tens of percent, so they compare as round medians
- `proc_pid_rusage` exists on macOS alone, so Linux suites hold no `instructions` series
- `p_core_ratio` reads `ri_pcycles / ri_cycles` across the timing pass into `host`, and cold-start worker cases record it without the floor
- Type-check counts repeat exactly only with a fresh `--tsBuildInfoFile`, as a composite project otherwise reuses its build info and checks nothing
- Type-check harness excludes inherited bases and `files: []` solutions. Each program gets a fresh build info file
- `Memory allocs` and `Check time` from `tsc` vary between runs and stay out of `Suite` metrics
- Browser benchmarks require layout, style, and script durations from CDP `Performance.getMetrics` and record their deltas in test metadata
- Tinybench throughput goes to run context, as it derives per sample from latency

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-vitest` infers `bench` on any project holding `*.bench.ts`, with executor `@rasm/nx-vitest:bench`, `cache: false`, `parallelism: false`, and tag `bench:headless`, or `bench:host` where `metadata.host` is set:

| [INDEX] | [RUN]                                | [EFFECT]                                                        | [RECORDS]   |
| :-----: | :----------------------------------- | :-------------------------------------------------------------- | :---------- |
|  [01]   | `nx bench <project>`                 | Fresh-process rounds, counts compared with the stored baseline  | Ledger rows |
|  [02]   | `-c smoke`                           | 1 round under `BENCH_SMOKE=1`, each case once with its oracle   | Nothing     |
|  [03]   | `-c update`                          | Count rounds recorded after ratchet checks against `HEAD`       | Baseline    |
|  [04]   | `-c update --forceBaselineReset`     | Baseline update without the ratchet                             | Baseline    |
|  [05]   | `nx bench <project> -c smoke -- <f>` | Filtered run, refused outside smoke under a `benchmarks` folder | Nothing     |
|  [06]   | `-c paired`                          | Merge-base and head rounds alternating in fresh processes       | Ledger rows |

Default runs compare the [04] counts by class and leave `wall_ns` to `-c paired`:
- Type-check counts are exact, one round deciding them
- Heap-profile counts, `instructions`, and `resident_peak_bytes` are sampled, with r rounds per side where `2 / C(2r, r) < alpha / m`
- Executor computes r from the case list before measuring, as 3 rounds give a smallest p of 0.1 and decide nothing

Raw samples reach the gate through one path:
- Provider writes `{ host, benchmarks: { <name>: { digest, metrics } } }` into `test.meta`, and Vitest returns tinybench results with samples
- `@rasm/nx-vitest:run` reads each `TestCase`, converts tinybench latency from milliseconds to nanoseconds, and merges provider metrics by name
- `Suite.forGate` keeps throughput, rate, and ratio metrics out of the comparison
- `Suite.merge` keeps each round's series per metric, refusing rounds with different coverage, digest, or unit
- `BenchGate` writes the `Suite` (`ecosystem: typescript`, `suite: <project>`) to `outputDir` and calls the gate
- Vitest's `writeResult` and `bench.from()` baselines stay unused, as stored baselines hold counts alone
- Harnesses outside Vitest run hyperfine through `Hyperfine.measure` into the same `Suite` and call `BenchGate.open(...).check`

Paired configuration:
- `BenchGate.base` writes `git archive <base>` into the gate's cached tree and runs `pnpm install --frozen-lockfile --offline` there
- Linking head `node_modules` into the base tree is refused, as pnpm's relative workspace links resolve back into head sources
- One round is one fresh Vitest process per side over the project's cases, each case's value the median of its tinybench samples
- Rounds run in ABBA order, and pairs with differing case lists, iteration counts, or batch size `k` are refused
- Pairs number `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` for m `wall_ns` series in the project, per gate.md [03]
- `nx` and `adobe` pair one hyperfine call or host session per side per round, under the gate's process floor

Harnesses pass no thresholds, as the gate holds them and its process floor covers hyperfine and host rows.

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                                           |
| :-----: | :---------------------------- | :------------------------------------------------------------------------- |
|  [01]   | Hosted `ubuntu-26.04`, x86-64 | `smoke` of affected `bench:headless`, heap counts, `@rasm/bench-typecheck` |
|  [02]   | Owner's Mac, `macbook-hosts`  | `paired`, heap counts with `instructions`, `adobe` host                    |

Hosted `ubuntu-26.04-arm` and Derby run no TypeScript configuration, as heap counts run on x86-64 and `proc_pid_rusage` exists on macOS alone.

## [06]-[PATTERNS]

One family registers each size through `BenchmarkCase` and asserts scaling through `Oracle.scale`. `plan(rooms)` stands for a fixture generator of the file:

```ts
import { BenchmarkCase } from '@rasm/bench/case';
import { Oracle } from '@rasm/bench/oracle';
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
|  [07]   | Packages sharing one file                                          | One file per package                                 |
|  [08]   | Cold start timed with process spawn (`execFileSync` per call)      | Child measuring its own load, `overriddenDuration`   |
|  [09]   | Dependency timed alone (a codec, driver, or validator call)        | Rasm operation that calls it, or no row              |
|  [10]   | Corpus from `git ls-files` with its count in the name              | Pinned `fixtures/` snapshot with a SHA-256 manifest  |
|  [11]   | Batch count in the name (`10k bbox queries`)                       | Provider batching, operation named once              |
|  [12]   | `toBeFasterThan` against another library as a gate                 | Paired run of Rasm's own operation                   |
