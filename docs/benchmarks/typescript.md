# [TYPESCRIPT_BENCHMARKS]

Vitest suites under `tests/benchmarks/typescript/` measure TypeScript libraries, products, and hosts. Use `docs/benchmarks/gate.md` for commands, the report, regimes, and metric names.

## [01]-[PACKAGES]

Vitest registers and reports benchmarks, and Rasm's provider measures them:

| [INDEX] | [PACKAGE]                | [ROLE]                    | [MEMBERS]                                                                 |
| :-----: | :----------------------- | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | `vitest`                 | Registration and reports  | `bench` fixture, `bench(...).run`, `benchmark.provider`                   |
|  [02]   | `tinybench`              | Timing engine in provider | `Bench`, automatic host timestamps, `classifyTimerSaturation`             |
|  [03]   | `node:v8`                | Heap measurement          | `startHeapProfile`, `getHeapStatistics().external_memory`                 |
|  [04]   | `@rasm/darwin/processes` | Hardware counters         | `resourceUsage` over `proc_pid_rusage(RUSAGE_INFO_V6)` through `node:ffi` |
|  [05]   | `hyperfine`              | Whole-process harnesses   | `--metrics`, `--export-json`                                              |
|  [06]   | `@typescript/native`     | Type-check cost           | `tsc --extendedDiagnostics` with a fresh `--tsBuildInfoFile`              |
|  [07]   | `effect`                 | Programs under measure    | `Layer.build`, `Effect.runPromiseWith`, `Effect.runSyncWith`              |

Vitest runs `bench(name, options, fn)` registrations inside an `it` body and hands each group to the module named by `benchmark.provider`, which returns one tinybench-shaped `BenchResult` per registration. `BenchmarkProvider` is the one place that adds counters, allocation profiles, output digests, and host facts to every result.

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
    <concept>.ts              fixture generator or corpus shared by the category's files (passage.ts)
    <concept>.worker.ts       worker entry a cold-start benchmark spawns
    fixtures/                 pinned inputs, README.md naming source, license, and SHA-256
  typecheck/                  @rasm/bench-typecheck, compiler counts for concrete library programs
  <product>/                  @rasm/bench-<product>, one project per benchmarked product (nx/ a hyperfine harness)
  atelier/                    @rasm/bench-atelier, Adobe host benchmarks with metadata.host set to adobe
tests/support/typescript/bench/  @rasm/bench, the harness every benchmark project imports
  vitest.ts                   benchConfig: Node and Chromium benchmark projects over @rasm/testing/vitest discovery
  workload.ts                 Workload.measure: registers, runs, and verifies a list of workloads
  sampler.ts                  sample: batch calibration, timing, probe passes, and digests of one group
  provider.ts                 nodeProvider: heap counters and host record, with an optional counter probe
  provider.config.ts          Portable Node provider
  browser-provider.ts         Chromium provider reading layout, style, and script durations over CDP
  runner.ts                   runBenchmarks: merge-base comparison command of harnesses outside Vitest
  subprocess.ts               measureCommands: hyperfine rows over a scratch folder and fixed environment
```

Layout rules:
- One project per category limits `nx affected -t bench` and each paired run to the categories a change reaches
- Shared configuration retains each package's root and benchmark IDs, so changes select each affected package independently
- `*.browser.bench.ts` files select a separate headless Chromium project with the browser provider, and Node excludes those files
- `libraries/macos/provider.config.ts` records instruction counts and performance-core ratio. Benchmark targets own its code generation dependencies
- Hosts keep a top-level folder named for the host, with no `hosts/` level, and headless packages of a host stay in their category
- Products keep one project each, as products differ in dependencies, fixtures, and harness kind
- Harnesses outside Vitest export the `modes` they pass to `runBenchmarks`, and `@rasm/nx-typescript` infers one `bench` configuration per mode
- Support modules sit in `@rasm/bench/*`, so a category project holds benchmark files and fixtures alone

Series identities come from names, and renaming any level starts a new series:
- Decoded names join the module path relative to the project, the test's full name, the group, and the bench name
- `describe` takes the package specifier (`'@rasm/vector'`)
- `it` names one operation family (`'SVG parse and analytic path measure'`)
- Workload names take `<receiver>.<member> <unit>` with the Rasm member, never the dependency it calls (`'Region.unionAll disks'`)
- `Workload.measure` appends each input's size to the name (`Region.unionAll disks 1000`)

Code members take one spelling across projects:

| [INDEX] | [MEMBER]      | [NAME]                                  | [HOLDS]                                                   |
| :-----: | :------------ | :-------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Inputs        | `[size, input]` pairs                   | Sizes of one family, smallest first, a decade apart       |
|  [02]   | Fixture       | `<subject>(size)`, built outside `work` | Input of one size (`plan(rooms)`, `diskField(count)`)     |
|  [03]   | Measured call | `work(input)`                           | One public operation, returning a value or a promise      |
|  [04]   | Oracle        | `verify(output, input)`                 | Assertion on the output the timed function kept           |
|  [05]   | Digest        | `digest(output, input)`                 | Stable part of an output that changes between calls       |
|  [06]   | Hooks         | `beforeEach`, `afterEach`               | Vitest's own options, beside `work`, at a batch size of 1 |

## [03]-[WORKLOADS]

Benchmarks measure public Rasm operations over inputs shaped like production data:
- Each `work` calls a Rasm export, and a case timing a dependency alone has no row, as the dependency owns that cost
- Catalog aliases resolving a dependency name to a Rasm build (`harfbuzzjs` to `@rasm/harfbuzz`) make its cases Rasm operations
- Fixtures come from pinned `fixtures/` corpora (stylesheets, ICC profiles), catalog packages (Material Symbols, fonts), or domain-shaped generators
- Corpora read from the live tree (`git ls-files`) change with every commit, so a refresh copies them into `fixtures/` and starts a new series
- Benchmark config sets `seed: 'bench'`. Generators split the `random` fixture per input with `random.fork(<label>)`
- Each family runs at least 2 sizes a decade apart, so fixed cost and growth show apart
- Growth bounds a count can state are assertions in the subject's cached `test` suite, and drift between revisions is the paired comparison's job
- Regimes that change an algorithm's path (Latin against Nastaliq shaping, holes against no holes) take separate families

Results stay observable so V8 keeps the work:
- Sampler keeps the last output of each timed batch, so V8 cannot drop the call
- `verify` runs before timing and after it, outside every measured call, and its assertion is the `cause` of an error naming the workload
- Provider computes SHA-256 digests of the first and last outputs, and fails a benchmark whose digest changed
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
|  [05]   | `live_bytes`          | Workload's live samples after a forced collection      | Sampled |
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
- Heap counts take allocations below the workload's own frames, so the harness, tinybench, and the profiler add nothing to them
- Retention subtracts measurements at distinct batch sizes. For isolated calls, take the larger of 2 samples with a fresh reset each time
- `getHeapStatistics().total_allocated_bytes` stays unused, as each reading pair adds allocation-buffer bias of hundreds of kilobytes
- `used_heap_size` deltas stay unused, as `isLive` samples after `forceGC` give retention with its allocation sites
- Typed array and `Buffer` contents sit outside the V8 heap, so `external_memory` holds them
- `instructions` count every thread, and V8 tiering moves them by tens of percent, so they compare as round medians
- `proc_pid_rusage` exists on macOS alone, so Linux suites hold no `instructions` series
- `p_core_ratio` reads `ri_pcycles / ri_cycles` across the timing pass into a `context` metric, and cold-start worker cases skip its floor
- Type-check counts repeat exactly only with a fresh `--tsBuildInfoFile`, as a composite project otherwise reuses its build info and checks nothing
- Type-check harness excludes inherited bases and `files: []` solutions. Each program gets a fresh build info file
- `Memory allocs` and `Check time` from `tsc` vary between runs and stay out of `Suite` metrics
- Browser benchmarks require layout, style, and script durations from CDP `Performance.getMetrics` and record their deltas in test metadata
- Tinybench throughput goes to run context, as it derives per sample from latency

## [05]-[INTEGRATION]

`@rasm/nx-vitest` infers `bench` on any project holding `*.bench.ts`, with executor `@rasm/nx-vitest:bench`, `cache: false`, `parallelism: false`, and tag `bench:host` where `metadata.host` is set, else `bench:headless`:

| [INDEX] | [RUN]                             | [EFFECT]                                                               | [REPORT]                 |
| :-----: | :-------------------------------- | :--------------------------------------------------------------------- | :----------------------- |
|  [01]   | `nx bench <project>`              | Fresh Vitest processes alternating merge base and head in ABBA pairs   | `head`, `base`, and rows |
|  [02]   | `nx bench <project> --base=<ref>` | Merge base of `HEAD` and `<ref>` in place of `nx.json` `defaultBase`   | `head`, `base`, and rows |
|  [03]   | `-c smoke`                        | One process under `BENCH_SMOKE=1`, each case once with its oracle      | `head` alone             |
|  [04]   | `nx bench <project> -- <filter>`  | Vitest filter both sides run alike, so the comparison covers its cases | As its run               |

Harness targets run `node cli.ts` through `nx:run-commands`, and `runBenchmarks` reads these flags:
- `--suite` selects one suite, every suite running by default
- `--mode` takes `compare` by default, `smoke`, or an exported profile mode, and modes other than `compare` run once with no verdict
- `--base` names the ref whose merge base with `HEAD` the comparison measures, `nx.json` `defaultBase` by default
- `nx` and `commands` export `profile`, writing Nx task profiles or Python import times under `.artifacts/bench/<ecosystem>/profiles`

Raw samples reach the gate through one path:
- Provider writes `{ host, benchmarks: { <name>: { digest, metrics } } }` into `test.meta`, and Vitest returns tinybench results with samples
- `@rasm/nx-vitest:run` reads each `TestCase`, converts tinybench latency from milliseconds to nanoseconds, and merges provider metrics by name
- `Suite.comparable` keeps throughput, rate, and ratio metrics out of the comparison
- `Suite.merge` keeps each round's series per metric, refusing rounds with different coverage, digest, or unit
- Vitest reports go to `outputDir`, and harness reports to `.artifacts/bench/<ecosystem>/<suite>.json`
- Vitest's `writeResult` and `bench.from()` baselines stay unused, as the merge base is the one reference
- Harnesses outside Vitest hand `runBenchmarks` one function per suite returning `Suite` rows, which the gate merges by round

Merge-base side:
- Harnesses outside Vitest build the base task graph from Nx's `NX_TASK_TARGET_*` variables
- Base checkouts install their own `node_modules`, as pnpm's relative workspace links in head's resolve back into head sources
- One round is one fresh Vitest process per side over the project's cases, each case's value the median of its tinybench samples
- Pairs with differing case lists, iteration counts, or batch size `k` are refused
- `nx` and `adobe` pair one hyperfine call or host session per side per round, under the gate's process floor

Harnesses pass no thresholds, as the gate holds them and its process floor covers hyperfine and host rows.

## [06]-[PATTERNS]

One `Workload.measure` call registers every workload at every size, runs them, and verifies each output. `plan(rooms)` stands for a fixture generator of the file:

```ts
import { Workload } from '@rasm/bench/workload';
import { Path } from '@rasm/vector/path';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Schema } from 'effect';
import { assert, describe, it } from 'vitest';

describe('@rasm/vector', () => {
    it('SVG parse and analytic path measure', async ({ bench }) => {
        const unit = PathMeasure.of(Schema.decodeSync(Path.Svg)(plan(1))).length;
        await Workload.measure(
            bench,
            [50, 500].map((rooms) => [rooms, { rooms, source: plan(rooms) }] as const),
            (workload) => [
                workload('path.svg-parse+measure rooms', {
                    work: ({ source }) => PathMeasure.of(Schema.decodeSync(Path.Svg)(source)).length,
                    verify: (length, { rooms }) => assert.closeTo(length, unit * rooms, 1e-5),
                }),
            ],
        );
    });
});
```

Effect services build once per `it`, and each call runs against the built context. `Store` and `fixture` stand for the file's service and generator:

```ts
it('store writes across row counts', ({ bench }) =>
    Effect.gen(function* () {
        const run = Effect.runPromiseWith(yield* Layer.build(Store.layer));
        const inputs = [100, 1000].map((count) => [count, fixture(count)] as const);
        yield* Effect.promise(() =>
            Workload.measure(bench, inputs, (workload) => [
                workload('store.put rows', {
                    work: (rows) => run(Store.use((store) => store.put(rows))),
                    verify: (written, rows) => assert.strictEqual(written, rows.length),
                }),
            ]),
        );
    }).pipe(Effect.scoped, Effect.runPromise),
);
```

Pass a generic function to `work` through an arrow (`(program) => run(program)`), as TypeScript infers no output type from the function alone.

## [07]-[BREAKS]

Each suite or case group names the production change that turns it red and the metric that change moves:

- `bench-adobe` `@rasm/acrobat` form fields: work per field added to the `suppressDialogs` proxies or to `ExtendScriptHost.reply` decoding (`wall_ns`, `alloc_bytes`)
- `bench-adobe` `@rasm/extendscript` lowering and bundling: pass or plugin added to `ExtendScript.lower`, `wrap`, or `bundleScript` (`wall_ns`, `alloc_bytes`)
- `bench-adobe` `@rasm/object-model` paths and encoding: `containment.reference` or `resolve` walking the tree past its index, or `encode` copying each node (`wall_ns`, `alloc_bytes`)
- `bench-adobe` Illustrator, InDesign, and Photoshop shortcuts: preference or shortcut files read or decoded more than once per read (`wall_ns`, `alloc_bytes`)
- `bench-ai` `@rasm/automation-tools` locate and recall: `InterfaceIndex.locate` or `recall` scanning every element of a capture (`wall_ns`, `alloc_bytes`)
- `bench-ai` `@rasm/mcp` tool calls: decode, encode, or queueing added per call to server dispatch (`wall_ns`, `alloc_bytes`)
- `bench-data` `@rasm/database` index plans: `Catalog.plan` comparing more of each table than the new index reads (`wall_ns`)
- `bench-data` `@rasm/database` insert and range select: statement prepared per row in `Table.insert`, or rows decoded twice in `Table.select` (`wall_ns`, `alloc_bytes`)
- `bench-data` `@rasm/format`: formatter built per call in place of once per locale and option set (`wall_ns`, `alloc_bytes`)
- `bench-data` `@rasm/object-storage`: extra copy of object bytes in `put` or `get`, or a read per key in `list` (`wall_ns`, `alloc_bytes`)
- `bench-data` `@rasm/quran`: slower row decoding in `Corpus.decode`, or text rebuilt per ayah in `corpus.text` (`wall_ns`, `alloc_bytes`)
- `bench-data` `@rasm/search`: index build or match doing more work per name or tab (a second pass, a copy of the index) (`wall_ns`, `alloc_bytes`)
- `bench-documents` `@rasm/pdf` imposition and assembly: page trees copied per page in `Imposition.impose` or `Assembly.merge` (`wall_ns`, `alloc_bytes`)
- `bench-documents` `@rasm/pdf` signing: document digested more than once in `Signatures.sign` or `verify` (`wall_ns`)
- `bench-documents` `@rasm/pdf` PDF/A: unchanged streams re-encoded in conversion, or objects parsed twice in `Validation.validate` (`wall_ns`, `alloc_bytes`)
- `bench-documents` `@rasm/pdf` page content and structure: content streams parsed more than once per page, or structure nodes serialized per write (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/color` rasters and LUTs: pixel loops allocating per pixel, or a transform rebuilt per call (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/color` gamut, palettes, ICC, and pigments: more samples, solver steps, or tag decoding per call than the result needs (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/color` schemes, glass, and ASE: contrast solving or swatch encoding repeated per color (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/iconography`: symbol optimization, sprite packing, or rasterizing repeated per symbol or size (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/vector` paths and measure: curve walks splitting or allocating per segment in bounds, transform, flatten, or measure (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/vector` booleans, strokes, and offsets: sweep testing more segment pairs, or offsets flattening curves the result keeps (`wall_ns`, `alloc_bytes`)
- `bench-graphics` `@rasm/vector` triangulation, medial axis, and spatial index: work per vertex or box beyond the algorithm, or `SpatialIndex.search` visiting nodes its box excludes (`wall_ns`, `alloc_bytes`)
- `bench-macos` `@rasm/macos-automation` interface map: `interfaceMap.observe` matching each control against every known control (`wall_ns`, `instructions`)
- `bench-macos` `@rasm/darwin`: extra system calls per record, process, or interface, or a slower polling interval in Vision recognition (`wall_ns`, `instructions`)
- `bench-messaging` `@rasm/cloudevents`: batch codecs encoding or decoding an event more than once, or the stream decoder buffering whole input (`wall_ns`, `alloc_bytes`)
- `bench-messaging` `@rasm/schema-registry`: schema looked up or compiled per record in the Avro or Protobuf codec (`wall_ns`, `alloc_bytes`)
- `bench-messaging` `@rasm/webhooks`: signature or body decoded more than once in `receiver.verify` (`wall_ns`, `alloc_bytes`)
- `bench-network` `@rasm/http`: signature base or content digest rebuilt per component, or `EventSource.parse` copying chunks (`wall_ns`, `alloc_bytes`)
- `bench-network` `@rasm/rpc`: per-call framing, serialization, or serial queueing added to the duplex client (`wall_ns`, `alloc_bytes`)
- `bench-network` `@rasm/ssh`: smaller SFTP request windows or an extra copy per chunk (`wall_ns`)
- `bench-observability` `@rasm/telemetry`: span encoding repeated per export, or file writes flushed per record (`wall_ns`, `alloc_bytes`)
- `bench-system` `@rasm/shell`: parse, resolution, or expansion doing work per line or word beyond one pass (`wall_ns`, `alloc_bytes`)
- `bench-system` `@rasm/tui`: list search or cursor travel recomputing the whole viewport per step (`wall_ns`, `alloc_bytes`)
- `bench-typography` `harfbuzzjs`: build of `@rasm/harfbuzz` slowing module load or `shape` (optimization level, added features) (`wall_ns`, `alloc_bytes`)
- `bench-typography` `icu`: build or baked data of `@rasm/icu` slowing load, segmentation, reordering, or case mapping (`wall_ns`, `alloc_bytes`)
- `bench-typography` `@rasm/typography` shaping, paragraphs, and kerning: shaping, line breaking, or kerning repeated per run, line, or glyph (`wall_ns`, `alloc_bytes`)
- `bench-typography` `@rasm/typography` faces and subsets: wOFF2 decoding or subsetting done more than once per face (`wall_ns`, `alloc_bytes`)
- `bench-web` `@rasm/web-hosting`: `Renderer.render` doing work per row beyond writing it (`wall_ns`, `alloc_bytes`)
- `bench-web` `@rasm/web-media`: image probe decoding more of the file than its header and placeholder need (`wall_ns`)
- `bench-web` `@rasm/web-ui`: `FocusStrip` placement per step, or listbox mount and keyed reorder touching more nodes (`wall_ns`, layout and style durations)
- `bench-oxlint` `oxlint-plugin-taraz`: rule visiting more nodes or building a matcher per file (`wall_ns`)
- `bench-stylelint` `stylelint-taraz`: entry importing more modules at load, or a rule doing more per declaration (`wall_ns`, `alloc_bytes`)
- `bench-varaq` `@rasm/varaq` ranking: `Rank.recent`, `Rank.index`, or `Rank.query` sorting or scanning beyond its order (`wall_ns`, `alloc_bytes`)
- `bench-nx` `graph`: `createNodes` of an `@rasm/nx-*` plugin reading more files or missing its node cache (`wall_ns`)
- `bench-nx` `affected`: target inputs widened, or a plugin graph step rehashing unchanged files (`wall_ns`)
- `bench-nx` `sync`: sync generator of an `@rasm/nx-*` plugin doing work per project it leaves unchanged (`wall_ns`)
- `bench-nx` `conformance`: rule in `tools/conformance/` walking the graph or files more than once (`wall_ns` of each rule)
- `bench-nx` `cache`: target outputs or inputs widened, or an executor run the cache cannot restore (`wall_ns`)
- `bench-nx` `batch`: batch implementation of an `@rasm/nx-*` executor doing setup per task (`wall_ns`)
- `bench-nx` `hk`: step added or widened in `.config/hk.pkl`, or a step cache missing on unchanged files (`wall_ns`, `step_<name>_ns`)
- `bench-atelier` Photoshop, InDesign, Illustrator, and Acrobat: work added to Atelier's `execute_script` path (checks, peer transport, result decoding) or its `view` render (`wall_ns` against `host_ns`)
- `bench-typecheck` `typecheck`: type in a `libs/typescript` program raising compiler work (`type_instantiations`, `type_count`, `symbol_count`)
