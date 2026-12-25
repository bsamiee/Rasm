# [TYPESCRIPT_BENCHMARKS]

Vitest suites under `tests/benchmarks/typescript/` measure TypeScript libraries, products, and hosts. Use `docs/benchmarks/gate.md` for commands, the report, regimes, and metric names.

## [01]-[PACKAGES]

Vitest registers and reports benchmarks, and Rasm's provider measures them:

| [INDEX] | [PACKAGE]                | [ROLE]                    | [MEMBERS]                                                                 |
| :-----: | :----------------------- | :------------------------ | :------------------------------------------------------------------------ |
|  [01]   | `vitest`                 | Registration and reports  | `bench` fixture, `bench(...).run`, `benchmark.provider`                   |
|  [02]   | `tinybench`              | Timing engine in provider | `Bench`, automatic host timestamps, `classifyTimerSaturation`             |
|  [03]   | `node:v8`                | Allocated bytes           | `getHeapStatistics().total_allocated_bytes`                               |
|  [04]   | `node:ffi`               | Retired instructions      | `perf_event_open` on Linux, `resourceUsage` of `@rasm/darwin` on a Mac    |
|  [05]   | `hyperfine`              | Whole-process harnesses   | `--metrics`, `--export-json`                                              |
|  [06]   | `@typescript/native`     | Type-check cost           | `Program.getStatistics` after its semantic diagnostics                    |
|  [07]   | `effect`                 | Programs under measure    | `Layer.build`, `Effect.runPromiseWith`, `Effect.runSyncWith`              |

Vitest runs `bench(name, options, fn)` registrations inside an `it` body and hands each group to the module named by `benchmark.provider`, which returns one tinybench-shaped `BenchResult` per registration. `BenchmarkProvider` is the one place that adds counters, allocated bytes, output digests, and host facts to every result.

## [02]-[LAYOUT]

Each library category holds one benchmark project, and hosts and products keep their own projects beside `libraries/`:

```text
tests/
├── benchmarks/typescript/
│   ├── vitest.config.ts                 # Discovers suites, selects the macOS provider when available
│   ├── libraries/<category>/            # @rasm/bench-<category>, one per libs/typescript/<category>
│   │   ├── package.json                 # devDependencies on the category's packages alone
│   │   ├── <package>.bench.ts           # One package (vector.bench.ts for @rasm/vector)
│   │   ├── <package>-<module>.bench.ts  # One module spanning regimes (pdf-content.bench.ts)
│   │   ├── <concept>.ts                 # Fixture generator or corpus shared by the category's files
│   │   ├── <concept>.worker.ts          # Worker entry a cold-start benchmark spawns
│   │   └── fixtures/                    # Pinned inputs, README.md naming source, license, SHA-256
│   ├── typecheck/                       # @rasm/bench-typecheck, compiler counts of each library per runtime
│   ├── atelier/                         # @rasm/bench-atelier, Adobe hosts, metadata.host adobe
│   └── <product>/                       # @rasm/bench-<product>, one per product (nx/ a hyperfine harness)
└── support/typescript/bench/            # @rasm/bench, the harness every benchmark project imports
    ├── vitest.ts                        # benchConfig: Node and Chromium projects over @rasm/testing discovery
    ├── workload.ts                      # Workload.measure: registers, runs, verifies workloads
    ├── sample.ts                        # sample: batch calibration, timing, counters, digests
    ├── node-provider.ts                 # nodeProvider: instructions, allocated bytes, host record
    ├── open-instructions.ts             # openInstructions: retired instructions of the main thread on Linux
    ├── provider.config.ts               # Node provider of every host, with no Mac framework
    ├── browser-provider.ts              # Chromium provider reading layout, style, script durations over CDP
    ├── cold-import.ts                   # coldImport: first import of a module in a fresh worker
    ├── run-benchmarks.ts                # runBenchmarks: comparison of two checkouts by harnesses outside Vitest
    └── measure-commands.ts              # measureCommands: hyperfine rows over a scratch folder and fixed environment
```

Layout rules:
- One project per category limits `nx affected -t bench` and each paired run to the categories a change reaches
- Shared configuration retains each package's root and benchmark IDs, so changes select each affected package independently
- `*.browser.bench.ts` files select a separate headless Chromium project with the browser provider, and Node excludes those files
- `libraries/macos/provider.config.ts` records instruction counts and performance-core ratio for every suite run on a Mac
- Hosts keep a top-level folder named for the host, with no `hosts/` level, and headless packages of a host stay in their category
- Products keep one project each, as products differ in dependencies, fixtures, and harness kind
- Harnesses outside Vitest export the `modes` they pass to `runBenchmarks`, and `@rasm/nx-typescript` infers one `bench` configuration per mode
- Support modules sit in `@rasm/bench/*`, so a category project holds benchmark files and fixtures alone

Series identities come from names, and renaming any level starts a new series:
- Decoded names join the module path relative to the project, the test's full name, the group, and the bench name
- `describe` takes the package specifier (`'@rasm/vector'`)
- `it` names one operation family (`'drawing opened from SVG path data'`)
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

Benchmarks answer whether an event somebody waits on got slower:
- Rows name what waits on an operation (a person after a keystroke, a build, an agent's call) and one edit to our code that turns them red
- Engines and packages that decide a time (cryptography, a database, `Intl`, a vendor's model) leave no row, as no edit here moves it
- Operations contained in a slower row leave none of their own, and each row holds one operation
- Costs with a right answer known in advance (requests per list, reads per path, parts in flight) are cases of the package's suite
- Rules and plugins one by one are a profiler's question, never a row each, as each judged metric adds pairs of processes to every other row

Workloads measure public Rasm operations over inputs shaped like production data:
- Each `work` calls a Rasm export, and a case timing a dependency alone has no row, as the dependency owns that cost
- Catalog aliases resolving a dependency name to a Rasm build (`harfbuzzjs` to `@rasm/harfbuzz`) make its cases Rasm operations
- Inputs come from repository files at a pinned commit, `fixtures/` (ICC profiles), catalog packages (fonts), or domain-shaped generators
- `extractCorpus(folder, commit)` of `@rasm/bench/extract-corpus` reads a folder as a commit held it, as the live tree changes with every commit
- Corpora are extracted inside the checkout, as a glob over files outside the working folder lists each folder up to their common parent
- Benchmark config sets `seed: 'bench'`. Generators split the `random` fixture per input with `random.fork(<label>)`
- Each family runs at least 2 sizes a decade apart, the larger one an input somebody has, so fixed cost and growth show apart. Time over sizes takes at least 4 where the curve itself is the question
- Growth bounds a count can state are assertions in the subject's cached `test` suite, and drift between revisions is the paired comparison's job
- Regimes that change an algorithm's path (Latin against Nastaliq shaping, holes against no holes) take separate families

Results stay observable so V8 keeps the work:
- Sampler keeps the last output of each timed batch, so V8 cannot drop the call
- `verify` runs before timing and after it, outside every measured call, and its assertion is the `cause` of an error naming the workload
- Provider computes SHA-256 digests of the first and last outputs, and fails a benchmark whose digest changed
- Executor compares digests across rounds, so an operation returning different output per process fails
- Inputs live in closures built at registration, never literals V8 folds, and cheap pure operations rotate through a precomputed input array

Short operations batch against a target of 100 µs in Node and 10 ms in Chromium.
- Batch size `k` is a power of ten, calibrated from calls filling 100 batches. Latency samples divide by `k`
- Paired runs calibrate on the merge base and reuse its `k` on head, as V8 compiles a loop differently per batch size
- `classifyTimerSaturation` over the batched samples refuses a benchmark, so no family needs a batch count in its name

Setup stays outside the measured call:
- Layers build once per `it` through `Layer.build` inside `Effect.scoped`, and `work` runs programs with `Effect.runPromiseWith(context)`
- Load WASM modules, fonts, and connections in `it`. Reset with `beforeEach` and batch size 1 to exclude setup and cleanup from measurement
- Work of a fresh worker or child process returns its own time as `{ overriddenDuration }`, a worker's without its startup
- Node loads modules natively (`experimental.viteModuleRunner: false`), and Chromium loads its provider through Vitest's browser module runner

Measured tasks use at least 250 ms and 3 iterations after 100 ms and 1 iteration of warmup, as each process gives a comparison one median. A task with per-call hooks uses 9 iterations after 3. Runs pass `--expose-gc`, `--hash-seed=1`, and `--random-seed=1` to Node, as V8 seeds string hashing and `Math.random` per process otherwise.

## [04]-[MEASUREMENTS]

One pass of tinybench measures time and costs, and no profiler runs in it:
1. Counters are read before and after each batch, outside its clock, and divide by the batch's calls
2. Allocated bytes are read once before and once after the pass, as one reading alone allocates 130 KB
3. A pass of empty calls of equal length states what tinybench and the readings cost, and both counters leave that out

| [INDEX] | [METRIC]              | [SOURCE]                                             | [CLASS] |
| :-----: | :-------------------- | :--------------------------------------------------- | :------ |
|  [01]   | `wall_ns`             | Tinybench latency samples divided by `k`             | Timing  |
|  [02]   | `instructions`        | Instructions retired in user mode, per operation     | Sampled |
|  [03]   | `alloc_bytes`         | Growth of `total_allocated_bytes` over the pass      | Sampled |
|  [04]   | `wall_ns`             | `hyperfine` `time_wall_clock` per process            | Timing  |
|  [05]   | `instructions`        | `hyperfine` `instructions` per process               | Sampled |
|  [06]   | `resident_peak_bytes` | `hyperfine` `memory_peak_resident` per process       | Sampled |
|  [07]   | `type_instantiations` | `Program.getStatistics` `instantiationCount`         | Exact   |
|  [08]   | `type_count`          | `Program.getStatistics` `typeCount`                  | Exact   |
|  [09]   | `symbol_count`        | `Program.getStatistics` `symbolCount`                | Exact   |

Measurement rules:
- `total_allocated_bytes` counts every allocation of the isolate at any size of workload. A heap profile returns one string, which outgrows V8's limit
- Both costs move by a few percent between processes, as V8 decides when to optimize, so they compare as medians of rounds under a tolerance
- Linux counts the main thread and every thread and process it starts later, so V8's helper threads stay out, and a cold start's own work is in
- Linux counters need `kernel.perf_event_paranoid` at 2 or below, and a host refusing them fails the run. Windows has none, so its runs judge time and allocation
- Typed array and `Buffer` contents sit outside the V8 heap, so `alloc_bytes` leaves them out
- V8 leaves a function unoptimized in some processes, which costs it up to 10 times the instructions, so a control of the counter hashes in native code
- Cold starts report no `alloc_bytes`, as another isolate allocates, and tasks with hooks none, as V8 hands out more memory at a time than one call takes
- Retention is a case of the subject's suite, as its right answer is zero
- `p_core_ratio` reads `ri_pcycles / ri_cycles` across the timing pass on a Mac into a `context` metric, and cold starts skip its floor
- Type-check harness builds one program per library and runtime config, with one checker and no Effect diagnostics
- `Memory allocs` and `Check time` from `tsc` vary between runs and stay out of `Suite` metrics
- Browser benchmarks record layout, style, and script durations from CDP `Performance.getMetrics`
- Nx writes plugin spans, a task trace and a CPU profile under `-c profile`, which explain a red row
- Tinybench throughput goes to run context, as it derives per sample from latency

## [05]-[INTEGRATION]

`@rasm/nx-vitest` infers `bench` on any project holding `*.bench.ts`, with executor `@rasm/nx-vitest:bench`, `cache: false`, and `parallelism: false`:

| [INDEX] | [RUN]                             | [EFFECT]                                                               | [REPORT]                 |
| :-----: | :-------------------------------- | :--------------------------------------------------------------------- | :----------------------- |
|  [01]   | `nx bench <project>`              | Fresh Vitest processes alternating merge base and head in ABBA pairs   | `head`, `base`, and rows |
|  [02]   | `nx bench <project> --base=<ref>` | Merge base of `HEAD` and `<ref>` in place of `nx.json` `defaultBase`   | `head`, `base`, and rows |
|  [03]   | `nx bench <project> -- <filter>`  | Vitest filter both sides run alike, so the comparison covers its cases | As its run               |

`@rasm/nx-typescript:bench` runs `node cli.ts` of a harness, and `runBenchmarks` reads these flags:
- `--suite` selects one suite, every suite running by default
- `--mode` names an exported profile mode, which runs each suite once with no verdict
- `--base` names the checkout to compare with, which the executor fills with the merge base. Without one each suite runs once
- `nx`, `commands` and `typecheck` export `profile`, writing Nx task profiles, Python import times or the checker's CPU profile under `.artifacts/bench/<ecosystem>/profiles`

Raw samples reach the gate through one path:
- Provider writes `{ host, benchmarks: { <name>: { digest, metrics } } }` into `test.meta`, and Vitest returns tinybench results with samples
- `@rasm/nx-vitest:bench` reads each `TestCase`, converts tinybench latency from milliseconds to nanoseconds, and merges provider metrics by name
- `Suite.regime` names throughput, rate and ratio metrics `context`, which comparisons leave out
- `Comparison.measure` keeps each round's series per metric, refusing rounds with different coverage, digest or unit
- Vitest reports go to `outputDir`, and harness reports to `.artifacts/bench/<ecosystem>/<suite>.json`
- Vitest's `writeResult` and `bench.from()` baselines stay unused, as the merge base is the one reference
- Harnesses outside Vitest hand `runBenchmarks` one function per suite returning `Suite` rows, which the gate merges by round
- Suites start each program with `environment`, the variables of the run with paths below head pointing into the measured checkout

Merge-base side:
- Base checkouts install their own `node_modules`, as pnpm's relative workspace links in head's resolve back into head sources
- One round is one fresh Vitest process per side over the project's cases, each case's value the median of its tinybench samples
- Pairs with differing case lists, iteration counts, or batch size `k` are refused
- `nx` starts one process per row, side and round, as each process gives one observation, and the gate decides the rounds

Harnesses pass no thresholds, as the gate holds them and its process floor covers hyperfine and host rows.

## [06]-[PATTERNS]

One `Workload.measure` call registers every workload at every size, runs them, and verifies each output. `plan(rooms)` stands for a fixture generator of the file:

```ts
import { Workload } from '@rasm/bench/workload';
import { Path } from '@rasm/vector/path';
import { Schema } from 'effect';
import { assert, describe, it } from 'vitest';

describe('@rasm/vector', () => {
    it('drawing opened from SVG path data', async ({ bench }) => {
        const unit = Schema.decodeSync(Path.Svg)(plan(1)).signedArea();
        await Workload.measure(
            bench,
            [50, 500].map((rooms) => [rooms, { rooms, source: plan(rooms) }] as const),
            (workload) => [
                workload('Path.Svg rooms', {
                    work: ({ source }) => Schema.decodeSync(Path.Svg)(source),
                    verify: (path, { rooms }) => assert.closeTo(path.signedArea(), unit * rooms, 1e-5),
                    digest: (path) => path.contours,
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

Each row names who waits, and the production change that turns it red in `wall_ns`, `instructions` or `alloc_bytes`:

| [INDEX] | [ROW]                                       | [WAITS]                                      | [BREAK]                                                         |
| :-----: | :------------------------------------------ | :------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `ExtendScript.compile`                      | Each `execute_script` call of an agent       | Second pass over the source                                     |
|  [02]   | `bundleScript`                              | Code generation of an Adobe package          | Module read or lowered twice                                    |
|  [03]   | `interfaceOutline.find`                     | Agent naming a control in a large window     | Live and remembered controls each traced or searched twice      |
|  [04]   | `interfaceMap.observe`                      | Every observation of an application          | Each control matched against every other                        |
|  [05]   | `Database.plan`                              | Deploys and starts                           | Constraints or columns scanned again for each table             |
|  [06]   | `Table.select`                              | Page loads                                   | Second decode per row                                           |
|  [07]   | `Corpus.decode`                             | Start of a reader                            | Part of a line printed twice, or slower decode per verse        |
|  [08]   | `rank new names`                            | Opening a command list                       | Second pass over the names                                      |
|  [09]   | `rank names by word`, misspelling, initials | Each keystroke                               | Every item split into words per keystroke                       |
|  [10]   | `Imposition.impose`                         | Person imposing a book                       | Page tree copied per page                                       |
|  [11]   | `Document.assemble`                         | Person merging a set                         | Document written twice                                          |
|  [12]   | `ConformanceReport.validate`                | Person checking a book                       | Engine run twice                                                |
|  [13]   | `TextLayout.of`                             | Search over a drawing set                    | Page read twice                                                 |
|  [14]   | `PageInventory.of`                          | Preflight                                    | Page run once per kind of object                                |
|  [15]   | `Comparison.text`                           | Comparing two issues of a set                | Document read twice                                             |
|  [16]   | `Comparison.pixels`                         | Same, by picture                             | Callback per sample in place of one per pixel                   |
|  [17]   | `StructureElement.write`                    | Tagging a book                               | Parent tree rebuilt per element                                 |
|  [18]   | `raster.to`, `lut.apply`                    | Export and grade of an image                 | Transform built per pixel                                       |
|  [19]   | `transform.apply`                           | Press conversion of an image                 | Lookup table rebuilt per call                                   |
|  [20]   | `Lut.of`, `profile.gamut`                   | Preview of a grade, gamut warning            | Node solved twice                                               |
|  [21]   | `dominantColors`                            | Colors of a dropped image                    | Second pass over the pixels                                     |
|  [22]   | `Pigment.recipe`                            | Mixing a paint                               | Extra solver steps                                              |
|  [23]   | `ColorScheme.derive`, `material`            | Start of a terminal or extension page        | Contrast solved per color                                       |
|  [24]   | `SpriteSheet.create`, `renderer.png`        | Icon builds                                  | Symbol drawn twice, or a renderer opened per symbol             |
|  [25]   | `Path.Svg`, `path.flatten`                  | Opening and drawing a plan                   | Command parsed twice, or allocation per segment                 |
|  [26]   | `Path.morph frame`                          | Each frame of a chart in motion              | Paths matched again per frame                                   |
|  [27]   | `marks.nearest`                             | Each pointer move over a chart               | Marks measured past the nearest                                 |
|  [28]   | `Region.unionAll`, `minkowski`              | Boolean or offset over a plan                | Sweep testing extra pairs                                       |
|  [29]   | `stroke.outline`, `Triangulation.of`        | Outline and fill of a drawing                | Extra work per vertex                                           |
|  [30]   | `MedialAxis.of`, `SpatialIndex.of`          | Center lines and hit testing                 | Search repeated per vertex                                      |
|  [31]   | `decodeEvents`                              | Long event stream                            | Buffer copied per chunk                                         |
|  [32]   | `shell.read+script.invocations`             | Each command an agent types                  | Resolution repeated per line                                    |
|  [33]   | `script.expand`                             | Same                                         | Word parsed again per expansion                                 |
|  [34]   | `list.Queried+cleared`                      | Each keystroke in a terminal list            | Every row built in place of the visible ones                    |
|  [35]   | `harfbuzz.import`, `icu.import`             | First line of text                           | Larger or slower module                                         |
|  [36]   | `segmenter.segment`                         | Line breaking                                | Build flags or baked data of `@rasm/icu`                        |
|  [37]   | `FontStack.runs+FontInstance.shape`         | Each paragraph                               | Shaping repeated per run                                        |
|  [38]   | `Paragraph.of`, `paragraph.compose`         | Each edit, resize and export of a text       | Breaks tried beyond the active set                              |
|  [39]   | `Paragraph.of optical kerning`              | Display type                                 | Outlines measured per pair                                      |
|  [40]   | `Fonts.open`, `Fonts.subset`                | First use of a face, site builds             | Second WOFF2 decode                                             |
|  [41]   | `HtmlRenderer.render`                       | Visitor of a portfolio                       | Page rendered or serialized twice                               |
|  [42]   | `ingestFile`                                | Person uploading a photograph                | Second decode of the whole picture                              |
|  [43]   | `listbox.mount`, `listbox.setProps`         | Opening and reordering a list                | Nodes replaced in place of moved                                |
|  [44]   | `Chart.of` as SVG, as canvas                | Dashboard whose data changed                 | Unchanged marks drawn again                                     |
|  [45]   | `Chart.live`                                | Each frame a person watches a live price     | Scene compiled twice a frame                                    |
|  [46]   | `downsample rows`                           | Person zooming into a long series            | Levels of a row read again for each extreme                     |
|  [47]   | `switcher.open`, `switcher.type`            | Shortcut to drawn tabs, keystroke to results | Index rebuilt per keystroke, or cards drawn past the strip      |
|  [48]   | `oxlint`, `stylelint`                       | Each save and check                          | Rule visiting more nodes, references read per sheet             |
|  [49]   | `graph`, `affected`, `sync`                 | Every `nx` command                           | Plugin reading more files, or missing its cache                 |
|  [50]   | `conformance`                               | Each check                                   | Rule walking the graph twice                                    |
|  [51]   | `cache`, `batch`                            | Fresh checkouts and cold builds              | Outputs widened, copied twice, or setup repeated per task       |
|  [52]   | `hk`                                        | Person after each edit                       | Step added or widened                                           |
|  [53]   | `view` in Photoshop                         | Each look an agent takes at a document       | Frame encoded twice                                             |
|  [54]   | `typecheck`                                 | Editor and check                             | Type that expands (`type_instantiations`)                       |
