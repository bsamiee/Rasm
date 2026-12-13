# [CPP_BENCHMARKS]

Guide to C, C++, and Objective-C++ benchmarks under `tests/benchmarks/cpp/`: packages, layout, workloads, measurements, Nx integration, and patterns.

## [01]-[PACKAGES]

Google Benchmark runs every case, and each other row supplies counters or explains a regression outside the gate:

| [INDEX] | [PACKAGE]                          | [ROLE]                                | [REACH]                                         |
| :-----: | :--------------------------------- | :------------------------------------ | :---------------------------------------------- |
|  [01]   | Google Benchmark                   | Runner, repetitions, JSON export      | Port `benchmark`, manifest feature `benchmark`  |
|  [02]   | `proc_pid_rusage` `RUSAGE_INFO_V6` | Process instructions, cycles, energy  | `Pmu_scope` on a bare-metal Mac, no privilege   |
|  [03]   | `thread_selfcounts`                | Instructions and cycles of one thread | XNU SPI `THSC_CPI_PER_PERF_LEVEL`, no privilege |
|  [04]   | `perf_event_open`                  | Instructions, cycles, branch misses   | `Pmu_scope` on Linux                            |
|  [05]   | `kperf` and `kperfdata` (`kpep`)   | Configurable PMU events               | `ProfilerManager` pass, root, bare metal        |
|  [06]   | `__DATA,__interpose` table         | Allocation counts and bytes           | `rasm-bench-interposer` on macOS                |
|  [07]   | Global `operator new` replacement  | Allocation counts and bytes           | `rasm-bench` on Linux and Windows               |
|  [08]   | `xctrace` templates                | Trace of one case                     | Xcode, outside the gate                         |

Google Benchmark members the suites use:
- `RegisterBenchmark(name, fn)` with `Arg`, `Args`, `ArgsProduct`, `Range`, `RangeMultiplier`, `DenseRange`, `ArgName`, and `ArgNames`
- `Setup` and `Teardown` callbacks around each run of the loop, and `MinTime`, `MinWarmUpTime`, and `Iterations` per case
- `UseManualTime` with `State::SetIterationTime` for GPU work, `UseRealTime` for work spanning threads, `MeasureProcessCPUTime` for pools
- `Threads`, `ThreadRange`, `ThreadPerCpu`, and `ThreadRunner(factory)`, which runs a case's threads through a caller's scheduler
- `KeepRunningBatch(n)`, which counts `n` iterations per loop turn so one pause covers a batch
- `Counter{value, flags, OneK}` with `kIsRate`, `kAvgIterations`, `kAvgThreads`, `kIsIterationInvariant`, and `kInvert`
- `SetBytesProcessed`, `SetItemsProcessed`, and `SetComplexityN` with `Complexity(oN)` or a `BigOFunc` fitting an asymptote across sizes
- `MemoryManager` (`Start`, `Stop(Result&)`) in a separate pass of `min(16, iterations)` iterations after each timed repetition
- `ProfilerManager` (`AfterSetupStartWithState`, `BeforeTeardownStopWithState`) in another pass at the timed iteration count
- `SkipWithError` and `SkipWithMessage`, which the gate refuses; inside a ranged `for (auto _ : state)` loop the body follows each with `break`
- `AddCustomContext(key, value)` into JSON `context`, and `MaybeReenterWithoutASLR(argc, argv)`, which re-executes on Linux alone
- `DoNotOptimize(T&)`, an `asm volatile` with a `"memory"` clobber, which makes a following `ClobberMemory` redundant

Measured runs pass `--benchmark_repetitions`, `--benchmark_enable_random_interleaving=true`, `--benchmark_min_warmup_time`, and `--benchmark_out` with `--benchmark_out_format=json`. `--benchmark_min_time` takes `<seconds>s` or `<count>x`.

Releases that start `MemoryManager` before `Setup` and stop it after `Teardown` need the allocation tracker to open its own window at the loop's first iteration and close it at the last, a window the runner owns once it scopes the memory pass to the loop. `PauseTiming` leaves the memory pass counting, so the tracker keeps its own pause state.

Rejected packages:

| [INDEX] | [PACKAGE]                            | [REASON]                                                                             |
| :-----: | :----------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `nanobench`                          | No memory or profiler hook, counters on Linux alone, report templates of its own     |
|  [02]   | Catch2 `BENCHMARK`                   | Bootstrap inside a test run, no memory, counter, or manual time hook                 |
|  [03]   | `--benchmark_perf_counters` (libpfm) | No `libpfm` port in vcpkg, and port `benchmark` leaves `BENCHMARK_ENABLE_LIBPFM` off |
|  [04]   | Google Benchmark `tools/compare.py`  | Two-sided U test that prints and never fails, and runs A then B in sequence          |
|  [05]   | `heaptrack`                          | Collector on Linux alone, profiling call stacks in place of per-case counts          |
|  [06]   | Valgrind Cachegrind and Callgrind    | No arm64 macOS build                                                                 |
|  [07]   | Custom timer harnesses               | Each rebuilds repetition, statistics, and export                                     |

## [02]-[LAYOUT]

Suites mirror library packages, one executable per library target:

```text
tests/benchmarks/cpp/
  <category>/<package>/          # libs/cpp/<category>/<package>/
    CMakeLists.txt               # guard, add_executable(<library target>-bench), links
    main.cpp | main.mm           # registration and run_main alone
    <operation>.cpp | .mm        # cases of one operation family and their fixtures
tests/support/cpp/
  bench/                         # rasm-bench: runner, oracle, counters, allocation tracking
  rhino/                         # rasm-rhino-bench: Rhino SDK links one host needs
```

- Suite folders take the library package path, `libs/cpp/data/handles/` benchmarking at `tests/benchmarks/cpp/data/handles/`
- Executables take the library target name with `-bench` (`rasm-handles-bench`, `rasm-denoising-bench`), which `executor.ts` takes as suite name
- Files take `snake_case` operation names (`find.cpp`, `builds.mm`), with `.mm` where a file calls Objective-C
- `CMakeLists.txt` returns before `project()` where manifest feature `benchmark` is unselected or a linked target is absent
- Support folders hold code 2 or more suites read, and `tests-layout` conformance refuses `support` and `harness` folders under `tests/benchmarks`
- Root `CMakeLists.txt` adds each suite under `[BENCHMARKS]` after `[SUITES]`
- Cases call a symbol a header declares: a C ABI function (`rasm_rhino_points_morph`) or an internal header member (`scene::prepare` in `cache.hpp`)
- Functions a `.mm` file alone defines (`morph_points`, `solve_motion`) get measured through their declared caller, never a redeclaration

Benchmark names are ledger keys, stable across commits and spelled from code names:
- Names take `<package>/<operation>[/<variant>]` in `snake_case`, the operation being the function the case calls (`handles/find/shuffled`)
- Parameters take `ArgName` or `ArgNames`, so a run reads `handles/find/shuffled/count:16384` in place of a bare number
- Variants a template parameter selects become a name segment, never an argument holding an enumerator index
- Counters take canonical names of `docs/benchmarks/gate.md`, per-operation counts with `kAvgIterations` and per-case peaks with `kAvgThreads`, and rates go to run context

Suite members follow `docs/Naming.md`, and these forms name their role:
- Case functions take the operation they measure (`find`, `prepare`), with variants as template arguments (`find<Order::shuffled>`)
- Fixture builders take `<input>_of(size, Deterministic_lcg&)` (`pool_of`, `list_of`) and return the input whole
- Oracle values take `expected_<result>`, computed once from the fixture before the loop
- Seeds take one `constexpr std::uint32_t <package>_seed`, mixed with the size argument for each fixture

## [03]-[WORKLOADS]

Cases measure one Rasm operation each, over inputs a production caller passes:
- Inputs take production shapes: display lists a Swift or .NET caller defines, real tessellation sizes, frames at 512² to 3840×2160
- Sizes cross the cache levels JSON `context.caches` records (L1D, L2, last level), one size inside each and one past the last
- Distributions name their case (shuffled access, stale handles, clustered points, Zipf keys)
- Operation mixes copy production ratios, a cache case running hot hits, misses, evictions, and inserts in its caller's proportions
- Size distributions recorded from production sit beside the suite as data files of per-size probabilities
- Fixtures come from `Deterministic_lcg` with a fixed seed mixed with the size, so every invocation of a paired run measures identical input
- Fixtures, oracles, and output checks sit outside the loop
- Cases consuming their input refill `n` fixtures per pause through `KeepRunningBatch(n)`, so one pause covers a batch
- Results leave the loop through `measure`, which passes each result to `DoNotOptimize`
- Inputs read per iteration pass through `make_unpredictable`, keeping the compiler from folding a constant input
- Oracles digest the last result (`digest_doubles`, `mix_f64`) and compare it with `expected_<result>` after the loop through `verify_oracle`
- Numerical cases report accuracy (`denoised_mse`, backward error) as run context beside time
- Cold-cache cases evict through `Cache_evictor` inside a pause and say `cold` in their name, as warm cases are the default
- GPU cases measure CPU submission, GPU execution, and end-to-end latency as separate names

Samples come from repetitions and invocations, never iterations:
- Google Benchmark grows iterations until CPU time, or real or manual time where a case asks for it, passes `MinTime`
- First repetitions fix the iteration count, and later repetitions reuse it
- Random interleaving shuffles repetitions of all cases through one process from `std::random_device`, so drift lands on every case alike
- Repetitions sample variation inside one process, and only separate invocations sample variation between processes
- Warmup (`--benchmark_min_warmup_time`) runs before the first repetition, and its iteration estimate goes unused
- Outliers stay in the sample, since a choice made after seeing the data lets real regressions pass

Noise sources and their handling:

| [INDEX] | [SOURCE]                         | [HOST]   | [HANDLING]                                                                           |
| :-----: | :------------------------------- | :------- | :----------------------------------------------------------------------------------- |
|  [01]   | Scheduling onto efficiency cores | `Darwin` | `QOS_CLASS_USER_INTERACTIVE`, `p_core_ratio` below 0.98 refuses the run              |
|  [02]   | Timer tick of 41.67 ns           | `Darwin` | `hw.tbfrequency` of 24 MHz, manual intervals of 10 µs or longer                      |
|  [03]   | Thermal and power state          | `Darwin` | `run_main` refuses a run off nominal thermal state or AC power                       |
|  [04]   | Load from other processes        | Both     | JSON `context.load_avg` recorded, one benchmark process at a time                    |
|  [05]   | Frequency scaling and turbo      | `Linux`  | `cpupower frequency-set --governor performance` on dedicated machines                |
|  [06]   | Address layout                   | `Linux`  | `MaybeReenterWithoutASLR` as the first call of `run_main`                            |
|  [07]   | Machine state between sessions   | Both     | Timing compared only inside one paired session                                       |
|  [08]   | Code placement of hot loops      | Both     | `[[gnu::noinline, gnu::aligned(128)]]` case bodies, aligned rebuild before a verdict |

`run_main` reads `NSProcessInfo.thermalState`, as `pmset -g therm` prints no thermal level on Apple Silicon. Row [08] fixes where a function starts and leaves its loops free to move, so a suspect verdict rebuilds both sides with `-falign-functions=64 -falign-loops=16`, then `-falign-loops=64`, and reads a difference that follows the alignment as placement.

## [04]-[MEASUREMENTS]

Each metric has one source:

| [INDEX] | [METRIC]                     | [SOURCE]                                              | [HOSTS]                     |
| :-----: | :--------------------------- | :---------------------------------------------------- | :-------------------------- |
|  [01]   | `wall_ns`, `cpu_ns`          | Google Benchmark timer, in `time_unit`                | Paired session alone        |
|  [02]   | `alloc_count`, `alloc_bytes` | `MemoryManager` pass                                  | Every host                  |
|  [03]   | `peak_bytes`                 | Peak live bytes of the memory pass                    | Every host                  |
|  [04]   | `live_bytes`                 | Zone bytes in use (macOS), frees (Linux)              | Every host                  |
|  [05]   | `instructions`               | `ri_instructions`, or `perf_event_open`               | Bare metal, Linux PMU hosts |
|  [06]   | `cycles`, `energy_nj`        | `ri_cycles`, `ri_energy_nj`                           | Paired session alone        |
|  [07]   | `footprint_bytes`            | `ri_interval_max_phys_footprint`                      | Bare metal                  |
|  [08]   | `gpu_ns`                     | `GPUStartTime` and `GPUEndTime` to `SetIterationTime` | Paired session alone        |

Allocation rules:
- `alloc_count` divides allocations by `memory_iterations`, and a steady-state case holds it at 0
- `total_allocated_bytes` and `net_heap_growth` total `min(16, iterations)` iterations, so the decoder divides them by `memory_iterations`
- Interposer and zone counts cover every thread, so a case with library threads (OIDN, Dispatch) names them in its oracle and marks its counts sampled

Counter rules:
- `rusage` counts cover the whole process and every exception level, and the `proc_pid_rusage` calls inside each pause add to them
- `thread_selfcounts` reads the calling thread alone, which suits single-threaded cases
- Instruction counts follow code, input, and kernel work the process triggers (page faults, syscalls), and spin waits add counts under contention
- Recount accumulates instructions and cycles on non-virtualized machines alone, so `Pmu_scope` publishes no CPI counter where `ri_cycles` stays 0
- `phys_footprint_bytes` and `lifetime_max_phys_footprint_bytes` hold process history, which interleaving reorders, and stay out of the gate
- `footprint_bytes` covers one case once `Pmu_scope` calls SPI `proc_reset_footprint_interval` at each window start
- `kpep` events (`BRANCH_MISPRED_NONSPEC`, `L1D_CACHE_MISS_LD`, `INST_SIMD_ALU`) read through `kpc_get_thread_counters` in a `ProfilerManager` pass
- `kpep` setup runs `kpep_db_create`, `kpep_config_add_event`, `kpc_force_all_ctrs_set`, `kpc_set_config`, and `kpc_set_thread_counting` once, as root
- `kpep` event names come from `/usr/share/kpep/<cpu>.plist` for the running `hw.cpufamily`
- Linux `perf_event_open` groups events under one leader with `exclude_kernel` set
- Linux reads `PERF_FORMAT_TOTAL_TIME_ENABLED` and `PERF_FORMAT_TOTAL_TIME_RUNNING` to scale multiplexed counts
- GPU cases read time from completed command buffers, and overlapping frames take the span from earliest `GPUStartTime` to latest `GPUEndTime`
- I/O cases (`.3dm` archives, EXR) report `bytes_per_second` as run context over a file the fixture wrote outside the loop, and name a cold page cache

Counter access by host:

| [INDEX] | [HOST]                        | [PROCESS]            | [PMU]                                                      |
| :-----: | :---------------------------- | :------------------- | :--------------------------------------------------------- |
|  [01]   | Owner's Mac (`macbook-hosts`) | `rusage` CPI, energy | `kpep` as root                                             |
|  [02]   | Hosted `xcode-27`             | CPI reads 0          | None, `kpc` reports no counters                            |
|  [03]   | Hosted `ubuntu-26.04`         | None                 | Software events alone                                      |
|  [04]   | Hosted `ubuntu-26.04-arm`     | None                 | `perf_event_open` after `kernel.perf_event_paranoid=2`     |
|  [05]   | Derby                         | None                 | `perf_event_open` instructions, cycles, branches on x86-64 |

Use `docs/benchmarks/metal.md` for GPU timing rules of Metal cases.

Use `cpp:metal` for GPU counter sample buffers and pass timestamps. Use `xcrun xctrace record --template 'CPU Counters'`, `'Processor Trace'`, or `'Metal System Trace'` to explain a regression the gate found.

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-cpp` infers target `bench` for a project holding executables that reach `benchmark::benchmark`, in presets with build type `Release` (`release`, `xcode`):
- `nx bench <project> -c xcode` builds the project's targets, runs each executable, decodes its JSON, and gates counts against the stored baseline
- Configuration `smoke` passes `--benchmark_dry_run=true`, running every case for one iteration, oracles included, and records nothing
- Configuration `update` records the run's counts as the baseline, refused where the ratchet finds a looser count
- Configuration `paired` runs base and head builds in one session and writes ledger rows alone
- Arguments after `--` reach the executable (`--benchmark_filter`), and the gate refuses them outside `smoke`, as a baseline covers one whole run
- Projects take tag `bench:host` where an executable links Metal, AppKit, app frameworks, or `hostPackages` (`rhino_sdk_cpp`), else `bench:headless`
- Projects linking a host carry `metadata.host` naming it (`metal`, `rhino`), so host benchmarks run on their host

Decoders turn Google Benchmark JSON into a `Suite`:
- Rows group by `run_name`, each repetition row is one sample, and aggregate rows (`_mean`, `_median`, `_stddev`, `_cv`) drop
- Times scale to nanoseconds from `time_unit`, and a row with `error_occurred` or `skipped` fails the suite
- `memory_iterations` and the other run fields (`iterations`, `repetitions`, `threads`) describe the row and never become metrics
- Host facts take `context.date` and `num_cpus` alone, and `caches`, `mhz_per_cpu`, `aslr_enabled`, `load_avg`, and custom context belong in `host`

Native names map to canonical names:
- `real_time` -> `wall_ns`, `real_time` of a `/manual_time` run -> `gpu_ns`, `cpu_time` -> `cpu_ns`
- `allocs_per_iter` -> `alloc_count`, `max_bytes_used` -> `peak_bytes`
- `total_allocated_bytes` and `net_heap_growth` divided by `memory_iterations` -> `alloc_bytes` and `live_bytes`
- `rasm-bench` counters register `instructions`, `cycles`, and `energy_nj` with `kAvgIterations`, and `footprint_bytes`, a per-case interval peak, with `kAvgThreads`
- `ipc`, `p_ipc`, `items_per_second`, `bytes_per_second`, `mpix_per_sec`, and `denoised_mse` go to run context
- `p_core_ratio` goes to `host`, and GPU time reaches the decoder through `real_time` of a `UseManualTime` case alone
- Fields outside these rows fail the case, as an unnamed counter holds no class

Metric classes by source:
- Memory-pass counts of a case on one thread are exact, and a case with library threads marks them sampled
- `instructions` from `ri_instructions`, `thread_selfcounts`, or `perf_event_open` and `footprint_bytes` are sampled, as kernel work moves them
- `wall_ns`, `cpu_ns`, `gpu_ns`, `cycles`, and `energy_nj` are timing, recorded under `paired` alone

Configuration `paired` follows gate.md [02]:
- Executor writes `git archive <merge-base>` into `.artifacts/bench/paired/<sha>/` and builds it with the head's preset, cached per commit
- Base and head executables alternate invocations in ABBA order, and each invocation is one round of `Suite.rounds`
- Each invocation passes `--benchmark_repetitions` of at least 9 with random interleaving, and a case's round value is its repetitions' median
- Pairs follow gate.md [03] `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` for the project's m timed metrics

Stored count runs take one invocation for exact counts, and r invocations per side for sampled ones with `2 / C(2r, r) < alpha / m` over m sampled metrics (gate.md [03]).

Runners and the configurations each runs:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                             | [GATES]        |
| :-----: | :---------------------------- | :----------------------------------------------------------- | :------------- |
|  [01]   | Hosted `ubuntu-26.04`         | `smoke` and memory-pass counts of affected headless projects | Exact counts   |
|  [02]   | Hosted `ubuntu-26.04-arm`     | PMU `instructions` after `kernel.perf_event_paranoid=2`      | Sampled counts |
|  [03]   | Derby                         | Nightly x86-64 PMU `instructions`                            | Sampled counts |
|  [04]   | Hosted `xcode-27`             | `smoke`                                                      | Nothing        |
|  [05]   | Owner's Mac (`macbook-hosts`) | `paired` on dispatch, Mac counts, `bench:host` suites        | Timing, counts |

## [06]-[PATTERNS]

`measure` loops on the ranged `for`, which keeps the count in a register and needs no `ClobberMemory` after `DoNotOptimize`:

```cpp
template <std::invocable Run>
auto measure(benchmark::State& state, Run run) -> std::invoke_result_t<Run&> {
    const Pmu_scope pmu{state};
    std::invoke_result_t<Run&> last{};
    for (auto _ : state) {
        last = std::invoke(run);
        benchmark::DoNotOptimize(last);
    }
    return last;
}
```

Cases build their input and oracle once, measure one call, and check the last result:

```cpp
template <Order Access>
[[gnu::noinline, gnu::aligned(128)]] auto find(benchmark::State& state) -> void {
    const auto count = static_cast<std::size_t>(state.range(0));
    Deterministic_lcg lcg{handles_seed ^ static_cast<std::uint32_t>(count)};
    const auto [pool, handles] = pool_of(count, Access, lcg);
    const auto expected_sum = sum_found(pool, handles);
    const auto last = rasm::bench::measure(state, [&] { return sum_found(pool, handles); });
    rasm::bench::verify_oracle(state, last == expected_sum, "pool find sum differs from its fixture");
    state.SetItemsProcessed(state.iterations() * std::ssize(handles));
    state.SetComplexityN(state.range(0));
}
```

`pool_of` returns a filled `rasm::data::Pool` and its handles in `Access` order, and `sum_found` folds `Pool::find` over the handles.

Registration states names, parameters, and complexity in one expression:

```cpp
auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array{
            benchmark::RegisterBenchmark("handles/find/sequential", find<Order::sequential>)->ArgName("count")->RangeMultiplier(8)->Range(64, 1 << 18)->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("handles/find/shuffled", find<Order::shuffled>)->ArgName("count")->RangeMultiplier(8)->Range(64, 1 << 18)->Complexity(benchmark::oN),
        };
    });
}
```

Cases consuming their input measure a batch and refill it under one pause:

```cpp
auto add_remove(benchmark::State& state) -> void {
    auto pools = std::views::repeat(pool_of(static_cast<std::size_t>(state.range(0))), churn_batch) | std::ranges::to<std::vector>();
    const Pmu_scope pmu{state};
    while (state.KeepRunningBatch(churn_batch)) {
        benchmark::DoNotOptimize(std::ranges::fold_left(pools, std::uint64_t{}, [](std::uint64_t digest, auto& pool) { return mix_u64(digest, churn(pool)); }));
        const Scoped_measurement_pause pause{state, pmu};
        std::ranges::for_each(pools, refill);
    }
}
```

`churn` removes and re-adds half the entries and returns their handle digest, `refill` restores occupancy, and `churn_batch` is a `constexpr` batch size.

GPU cases pass GPU time to the timer through `SetIterationTime` alone:

```cpp
const auto timed = submit_all(frames).and_then([&] { return sync(); }).and_then([&] { return gpu_span_of(commands); });
std::ranges::for_each(timed, [&](double seconds) { state.SetIterationTime(seconds); });
```

`gpu_span_of` returns latest `GPUEndTime` minus earliest `GPUStartTime` over completed command buffers, and the case registers with `UseManualTime()`.

Anti-patterns:

| [INDEX] | [ANTI_PATTERN]                                           | [FIX]                                                                     |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | One size, one distribution                               | Size range across cache levels, distribution per name                     |
|  [02]   | Benchmark of a `switch` or one field read                | Benchmark of the caller whose loop holds it                               |
|  [03]   | Benchmark of vendor code                                 | Benchmark of the Rasm entry calling it                                    |
|  [04]   | Redeclared internal function                             | Declared entry, a C ABI function or header member                         |
|  [05]   | Bare `Arg(1000)` naming nothing                          | `ArgName("count")` or `ArgNames`                                          |
|  [06]   | `while (state.KeepRunning())`                            | `for (auto _ : state)`, or `KeepRunningBatch(n)` for refills              |
|  [07]   | Pause and resume around every fast iteration             | `KeepRunningBatch(n)` with one pause per batch                            |
|  [08]   | Wall time of submit and sync reported as GPU time        | GPU span to `SetIterationTime`                                            |
|  [09]   | Summed `GPUEndTime - GPUStartTime` of overlapping frames | Span from earliest start to latest end                                    |
|  [10]   | Oracle checks inside the loop                            | Digest of the last result after the loop                                  |
|  [11]   | `rand()`, `std::random_device`, or clock seeds           | `Deterministic_lcg` seeded from `<package>_seed` and size                 |
|  [12]   | `Iterations(n)` to shorten a slow case                   | `MinTime` and repetitions, as a fixed count hides warmup                  |
|  [13]   | Mean of trials with the fastest and slowest dropped      | Every repetition to the gate                                              |
|  [14]   | Stored timing samples deciding a regression              | `paired` session against the merge base                                   |
|  [15]   | CPI counters of 0 published from a VM                    | No counter where `ri_cycles` stays 0                                      |
|  [16]   | Registration through `BENCHMARK` static variables        | `RegisterBenchmark` in `main`, as `-Wglobal-constructors` refuses globals |
