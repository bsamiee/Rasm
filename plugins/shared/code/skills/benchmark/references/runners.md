# [RUNNERS]

Runner defaults decide what a number means, and each section holds behavior that changes a result without an error.

## [01]-[ROUNDS]

Repetitions inside one process share layout, seeds, and compiled code, so each runner needs its own source of fresh processes and raw values:

| [INDEX] | [RUNNER]            | [FRESH_PROCESS]                        | [RAW_VALUES]                                |
| :-----: | :------------------ | :------------------------------------- | :------------------------------------------ |
|  [01]   | Vitest, tinybench   | Each invocation                        | Task samples under `retainSamples`          |
|  [02]   | Google Benchmark    | Each invocation, repetitions share one | `--benchmark_out`, one row per repetition   |
|  [03]   | `criterion`         | Each invocation                        | `sample.json`, `times` over `iters`         |
|  [04]   | `gungraun`          | Each case                              | Event counts per case                       |
|  [05]   | `tango`             | Each invocation, both builds inside    | Sample dump option                          |
|  [06]   | `package-benchmark` | Each benchmark                         | Histogram sorted by value, order lost       |
|  [07]   | BenchmarkDotNet     | `LaunchCount`, one by default          | Actual workload measurements of full JSON   |
|  [08]   | `pytest-benchmark`  | Each invocation                        | `stats.data` of `--benchmark-json`          |
|  [09]   | JMH                 | Each fork                              | `primaryMetric.rawData`, one array per fork |
|  [10]   | `hyperfine`         | Each run                               | `--export-json`, one value per run          |

Intervals a runner prints cover spread inside its processes alone, so a pair of them can part on layout with no code change.

## [02]-[VITEST]

Vitest hands cases to tinybench, which calls one function per sample:
- `bench.compare` finishes each case before starting the next, so order and heat fall on one side, and builds alternate as processes
- `toBeFasterThan` and `toBeSlowerThan` compare means with a `delta` and no test, and `retry` repeats them until one draw passes
- Stored results read back by `bench.from` compare time across sessions and machines
- Module runner turns each import into a getter call inside the region, so cases import built output or run with it off
- Samples bracket one call, and work shorter than a clock step returns its own batch time through `overriddenDuration`
- `overriddenIterationCost` states a whole batch's time, as the time budget otherwise counts one call per batch and runs far past its limit
- Cases stop once both `time` and `iterations` are met, and under task concurrency once either is
- `bench` exists in files `benchmark.include` matches alone
- Async detection calls the function once before setup, so a function consuming its input states `async` itself
- `subtractTimerOverhead` clamps short samples at zero, biasing every summary of them
- `throws: true` raises a case's error from its run, and without it a failed task stays in the result as a state
- Errors thrown in `afterAll` report as suite teardown with no case name
- V8 compiles by call count and argument shape, so both builds take one batch size, and mixed object shapes slow a call site for every later case
- Hash and random seeds change between processes unless `--hash-seed` and `--random-seed` fix them
- Node reuses compiled code from disk once a program enables its compile cache, and `NODE_DISABLE_COMPILE_CACHE` makes each start cold
- Type-check counts from `tsc --extendedDiagnostics` are exact over a fresh `--tsBuildInfoFile`, as an incremental run skips unchanged files
- Browser clocks are coarsened, so samples there need batches of milliseconds

Probes below are distinct keys in shuffled order, and each sample reports time per lookup:

```ts
const lookup = (bench: Bench, index: ReadonlyMap<string, number>, probes: ReadonlyArray<string>) =>
    bench.add(`index/lookup/${index.size}-keys`, () => {
        const start = bench.now();
        const found = probes.reduce((hits, key) => hits + Number(index.has(key)), 0);
        const elapsed = bench.now() - start;
        assert.strictEqual(found, probes.length / 2);
        return { overriddenDuration: elapsed / probes.length, overriddenIterationCost: elapsed };
    });
```

Half of `probes` are absent by construction, which fixes the count each batch must find.

## [03]-[GOOGLE_BENCHMARK]

- `DoNotOptimize` takes a non-const local, and a write into memory stays once its pointer escaped first and `ClobberMemory` follows
- `PauseTiming` and `ResumeTiming` each read clocks, which swamps short work, so refills go in batches under manual time
- `UseManualTime` reads `SetIterationTime` in seconds, called once per iteration
- `SkipWithError` marks one case and exits clean, so a report reader fails the run on `error_occurred`, and the case returns after the call
- `Complexity` fits and prints an order, and fails nothing
- Fixed `Iterations(n)` skips the search for a long enough run
- `--benchmark_perf_counters` reads nothing in a library built without libpfm
- `compare.py` runs one build after the other, omits cases with differing names, and prints its test result with a clean exit
- `MaybeReenterWithoutASLR` as first statement of `main` fixes addresses on Linux, where a container can refuse the call

## [04]-[RUST]

criterion:
- `iter` times dropping the returned value, `iter_with_large_drop` moves drops past the clock and holds each result until then
- `iter_batched` builds inputs outside the clock, and `BatchSize::PerIteration` adds clock overhead to each call, for inputs holding a scarce resource
- `iter_custom` returns a duration measured elsewhere, for child processes and device time
- Long cases switch to flat sampling under `SamplingMode::Auto`, and take fewer samples before a longer measurement time
- Duplicate case ids merge into one history with no warning
- Inputs built in a group's body run for every filter, so a lazy cell builds one when its case starts
- Its own change report compares with whatever last wrote the target folder, on whatever machine state that run had

gungraun:
- Callgrind counts repeat per input and binary, on a simulated processor with its own feature set, so run-time dispatch can pick another code path
- Threads run one at a time, and contention or parallel speed never shows
- Estimated cycles follow time loosely, so instructions and cache events are the counts to judge
- Cases are named by position in their list, and reordering rows compares one case with another
- Runner binary and library need one version, and benchmark binaries keep their symbols, as collection starts at one
- Valgrind has no arm64 macOS port, so counts for such a host come from a Linux machine or hardware counters

tango:
- Both builds load in one process and alternate call by call, which cancels drift and fixes one layout for the whole run
- Shared pools, files, and devices meet both builds at once, and such operations need alternating processes
- `hw-timer` reports processor ticks as nanoseconds, and exists on x86 alone
- Its noise threshold takes the tolerance judging the run, as a second limit decides some cases differently

## [05]-[SWIFT]

- `package-benchmark` runs a case until `maxDuration` or `maxIterations`, whichever comes first, after one warmup iteration by default
- Setup passed through `setup:` stays out of the measurement, and `startMeasurement` excludes earlier work of a body
- Errors thrown in a body or setup drop their case from the report with a clean exit, so a reader compares reported cases with declared ones
- Automatic units divide and round large values, and fixed units keep exact counts exact
- Filters and stored records address cases by name, so names hold no space or slash
- Allocation counting interposes the allocator and enlarges every allocation while linked, so timing builds leave it out
- Instruction counting adds a system call per sample, and reads zero in a virtual machine
- Closures are nonisolated unless marked, so an actor's hop enters the sample of a main-actor operation
- XCTest `measure` discards its first run and stores baselines per machine record, which a new machine silently lacks

## [06]-[BENCHMARKDOTNET]

- Reported intervals come from one process by default, and `LaunchCount` adds processes as rounds
- Outlier removal edits the series before its summary, so judgment reads raw workload measurements
- Methods return their result, and a lazy sequence is consumed inside the method, as returning it measures its creation
- `[IterationSetup]` forces one call per iteration, which suits operations of many milliseconds alone
- `OperationsPerInvoke` divides a batch, loop cost included in each reported operation
- In-process toolchains keep heap, caches, and tiered code from earlier cases, for hosts a child process cannot start
- In-process validation refuses `[Arguments]`, and `[Params]` or `[ParamsSource]` supplies case inputs there
- Child projects build under a time limit, and a large dependency tree passes it unless `BuildTimeout` rises
- Memory diagnoser reads process-wide allocation, so background threads enter it, and rounds bytes per operation
- Case ids include parameter text, so a parameter type with no text form names every row alike

## [07]-[PYTHON]

- `benchmark(fn)` calibrates calls per round against clock precision, and `benchmark.pedantic` skips calibration and takes rounds as given
- `pedantic` with `setup` allows one call per round, so a short mutating operation batches distinct inputs inside its function
- Returned value belongs to one call, and generators, views, and lazy frames return before any work
- `--benchmark-compare-fail` compares one statistic with a stored time and runs no test
- Tables sort by minimum, the one sample luck favored most
- JSON leaves out failed cases and never lists skipped ones, so a reader compares it with collected cases
- Runs under `pytest-xdist` disable benchmarks and pass
- String hashing varies set order and collisions per process unless `PYTHONHASHSEED` fixes it
- Numeric libraries start a thread per core on first use, so their thread count is set before import
- Cyclic collector runs inside samples unless disabled, and a disabled one hides cost an allocating operation causes

## [08]-[JVM]

- Forks are rounds, and zero forks run inside a process with a profile earlier cases shaped
- Inputs sit in non-final `@State` fields, as a constant folds through, and results return or go to a `Blackhole`
- `Level.Invocation` setup puts clock reads around each call and distorts short work
- Terminal operations that need no elements skip the pipeline before them (`count` on a mapped stream)
- `-prof gc` gives allocated bytes per operation, which repeats far better than time
- `SingleShotTime` with one iteration per fork measures cold code, its rounds being forks alone
- Benchmark classes sit in a named package, as generated code cannot import from an unnamed one

## [09]-[HYPERFINE]

- Each command runs as one block before the next, so builds alternate through separate invocations with a run apiece
- `--shell=none` runs a command directly, and a shell adds its own start to short ones, as it does to every setup and prepare step
- `--prepare` runs before each timed run, for caches and files a command consumes, and `--setup` once per command
- Programs detect a discarded output and skip formatting, so `--output=pipe` keeps the work a caller receives
- Nonzero exits stop a run unless ignored, and ignoring them times failures, so a separate call checks output first
- Preset `all` leaves out metrics a host cannot read with no message, so a report's reader names each metric it requires
- Counters cover the child alone on some systems, and a launcher starting its real program in another process reads nearly empty
- Peak memory of a small program can report the parent's own size at fork
