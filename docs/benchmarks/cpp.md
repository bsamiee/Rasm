# [CPP_BENCHMARKS]

Benchmark specification for C, C++, and Objective-C++ code under `libs/cpp/`, which drives the rebuild of `tests/benchmarks/cpp/`.

## [01]-[PACKAGES]

Google Benchmark runs every case, and each other row supplies counters or explains a regression outside the gate:

| [INDEX] | [PACKAGE]                          | [ROLE]                                | [REACH]                                         |
| :-----: | :--------------------------------- | :------------------------------------ | :---------------------------------------------- |
|  [01]   | Google Benchmark                   | Runner, repetitions, JSON export      | Port `benchmark`, manifest feature `benchmark`  |
|  [02]   | `proc_pid_rusage` `RUSAGE_INFO_V6` | Process instructions, cycles, energy  | `Pmu_scope` on a bare-metal Mac, no privilege   |
|  [03]   | `thread_selfcounts`                | Instructions and cycles of one thread | XNU SPI `THSC_CPI_PER_PERF_LEVEL`, no privilege |
|  [04]   | `perf_event_open`                  | Instructions, cycles, branch misses   | `Pmu_scope` Linux branch, to add                |
|  [05]   | `kperf` and `kperfdata` (`kpep`)   | Configurable PMU events               | `ProfilerManager` pass, root, bare metal        |
|  [06]   | `__DATA,__interpose` table         | Allocation counts and bytes           | `rasm-bench-interposer` on macOS                |
|  [07]   | Global `operator new` replacement  | Allocation counts and bytes           | `interposer_state.cpp` on Linux and Windows     |
|  [08]   | `xctrace` templates                | Trace of one case                     | Xcode, outside the gate                         |

Google Benchmark members the suites use, from `benchmark_api.h`, `state.h`, `counter.h`, `managers.h`, and `utils.h`:
- `RegisterBenchmark(name, fn)` with `Arg`, `Args`, `ArgsProduct`, `Range`, `RangeMultiplier`, `DenseRange`, `ArgName`, and `ArgNames`
- `Setup` and `Teardown` callbacks around each run of the loop, and `MinTime`, `MinWarmUpTime`, and `Iterations` per case
- `UseManualTime` with `State::SetIterationTime` for GPU work, `UseRealTime` for work spanning threads, `MeasureProcessCPUTime` for pools
- `Threads`, `ThreadRange`, `ThreadPerCpu`, and `ThreadRunner(factory)`, which runs a case's threads through a caller's scheduler
- `KeepRunningBatch(n)`, which counts `n` iterations per loop turn so one pause covers a batch
- `Counter{value, flags, OneK}` with `kIsRate`, `kAvgIterations`, `kAvgThreads`, `kIsIterationInvariant`, and `kInvert`
- `SetBytesProcessed`, `SetItemsProcessed`, and `SetComplexityN` with `Complexity(oN)` or a `BigOFunc` fitting an asymptote across sizes
- `MemoryManager` (`Start`, `Stop(Result&)`) in a separate pass of `min(16, iterations)` iterations after each timed repetition
- `ProfilerManager` (`AfterSetupStartWithState`, `BeforeTeardownStopWithState`) in another pass at the timed iteration count
- `SkipWithError` and `SkipWithMessage`, which the gate refuses, and which end the ranged `for (auto _ : state)` loop
- `AddCustomContext(key, value)` into JSON `context`, and `MaybeReenterWithoutASLR(argc, argv)`, which re-executes on Linux alone
- `DoNotOptimize(T&)`, an `asm volatile` with a `"memory"` clobber, which makes a following `ClobberMemory` redundant

`executor.ts` passes `--benchmark_repetitions`, `--benchmark_enable_random_interleaving=true`, `--benchmark_min_warmup_time`, and `--benchmark_out` with `--benchmark_out_format=json`, and `smoke` passes `--benchmark_dry_run=true`. `--benchmark_min_time` takes `<seconds>s` or `<count>x`, with `0.5s` as its default.

Google Benchmark `1.10.0` starts its `MemoryManager` before `Setup` and stops it after `Teardown`. Releases after it (`#2400`) start and stop it at the loop's first and last iteration, and `Allocation_tracker`'s `begin_timed_window` and `end_timed_window` go with that upgrade. Its pause and resume states stay, as `PauseTiming` leaves the memory pass counting.

Rejected packages:

| [INDEX] | [PACKAGE]                            | [REASON]                                                                             |
| :-----: | :----------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `nanobench`                          | No memory or profiler hook, counters on Linux alone, report templates of its own     |
|  [02]   | Catch2 `BENCHMARK`                   | Bootstrap inside a test run, no memory, counter, or manual time hook                 |
|  [03]   | `--benchmark_perf_counters` (libpfm) | No `libpfm` port in vcpkg, and port `benchmark` leaves `BENCHMARK_ENABLE_LIBPFM` off |
|  [04]   | Google Benchmark `tools/compare.py`  | Two-sided U test that prints and never fails, and runs A then B in sequence          |
|  [05]   | `heaptrack`                          | Collector on Linux alone, profiling call stacks in place of per-case counts          |
|  [06]   | Valgrind Cachegrind and Callgrind    | No arm64 macOS build                                                                 |
|  [07]   | Custom timer harnesses               | Highway, OIIO, Blender, and OpenVDB each rebuild repetition and export               |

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
- Counters follow the suffix rules `decode.ts` applies, listed in [04]-[MEASUREMENTS]

Suite members follow `docs/Naming.md`, and these forms name their role:
- Case functions take the operation they measure (`find`, `prepare`), with variants as template arguments (`find<Order::shuffled>`)
- Fixture builders take `<input>_of(size, Deterministic_lcg&)` (`pool_of`, `list_of`) and return the input whole
- Oracle values take `expected_<result>`, computed once from the fixture before the loop
- Seeds take one `constexpr std::uint32_t <package>_seed`, mixed with the size argument for each fixture

Current suites against this layout:

| [INDEX] | [SUITE]              | [MEASURES]                                  | [TARGET]                                          |
| :-----: | :------------------- | :------------------------------------------ | :------------------------------------------------ |
|  [01]   | `rhino/boundary`     | `rasm::data::Pool`, status mapping          | `data/handles`, headless, status mapping deleted  |
|  [02]   | `rhino/display-eval` | `scene::evaluate`, transitions, list checks | `rhino/interactive`                               |
|  [03]   | `rhino/sdk-pipeline` | Primitive builds, `scene::pick`, projection | `rhino/interactive`                               |
|  [04]   | `rhino/opennurbs`    | `ON_RTree`, `ON_NurbsCurve`, `ONX_Model`    | Deleted, as vendor code changes only with the SDK |
|  [05]   | `graphics/denoising` | `rasm_metal_denoiser_execute`, OIDN filters | `graphics/denoising`, one interval per case       |

`rasm-rhino-boundary-bench` links `rasm-rhino-abi` for a `Pool` that `libs/cpp/data/handles` owns alone, so `data/handles` builds headless in `release` and in the Linux CI job.

## [03]-[WORKLOADS]

Cases measure one Rasm operation each, over inputs a production caller passes:
- Inputs take production shapes: display lists a Swift or .NET caller defines, real tessellation sizes, frames at 512² to 3840×2160
- Sizes cross the cache levels JSON `context.caches` records (L1D, L2, last level), one size inside each and one past the last
- Distributions name their case (shuffled access, stale handles, clustered points), as abseil names `Uniform`, `Gaussian`, and `Zipf` keys
- Operation mixes copy production ratios, as abseil's `BM_CacheInSteadyState` runs 90 hot hits, 10 misses, one eviction, and one insert
- Size distributions recorded from production sit beside the suite as data files, as LLVM libc reads per-size probabilities from CSV
- Fixtures come from `Deterministic_lcg` with a fixed seed mixed with the size, so every invocation of a paired run measures identical input
- Fixtures, oracles, and output checks sit outside the loop
- Cases consuming their input refill `n` fixtures per pause through `KeepRunningBatch(n)`, as libc++ spreads `PauseTiming` over `BatchSize` 32
- Results leave the loop through `measure`, which passes each result to `DoNotOptimize`
- Inputs read per iteration pass through `make_unpredictable`, keeping the compiler from folding a constant input
- Oracles digest the last result (`digest_doubles`, `mix_f64`) and compare it with `expected_<result>` after the loop through `verify_oracle`
- Numerical cases report accuracy counters beside time (`denoised_mse`), as Eigen reports `backward_error` beside GFLOPS
- Cold-cache cases evict through `Cache_evictor` inside a pause and say `cold` in their name, as warm cases are the default
- GPU cases measure CPU submission, GPU execution, and end-to-end latency as separate names

Samples come from repetitions and invocations, never iterations:
- Google Benchmark grows iterations until CPU time, or real or manual time where a case asks for it, passes `MinTime`
- First repetitions fix the iteration count, and later repetitions reuse it
- Random interleaving shuffles repetitions of all cases through one process from `std::random_device`, so drift lands on every case alike
- Repetitions sample variation inside one process, and only separate invocations sample variation between processes (Eigen `.agents/benchmarking.md`)
- Warmup (`--benchmark_min_warmup_time`, 0.25 s in the executor) runs before the first repetition, and its iteration estimate goes unused
- Outliers stay in the sample, since a choice made after seeing the data lets real regressions pass

Noise sources and their handling:

| [INDEX] | [SOURCE]                         | [HOST]   | [HANDLING]                                                                           |
| :-----: | :------------------------------- | :------- | :----------------------------------------------------------------------------------- |
|  [01]   | Scheduling onto efficiency cores | `Darwin` | `QOS_CLASS_USER_INTERACTIVE`, `pcore_ratio` below 0.98 fails the case                |
|  [02]   | Timer tick of 41.67 ns           | `Darwin` | `hw.tbfrequency` of 24 MHz, manual intervals of 10 µs or longer                      |
|  [03]   | Thermal and power state          | `Darwin` | `thermalState`, `lowPowerModeEnabled`, power source into `context`                   |
|  [04]   | Load from other processes        | Both     | JSON `context.load_avg` recorded, one benchmark process at a time                    |
|  [05]   | Frequency scaling and turbo      | `Linux`  | `cpupower frequency-set --governor performance` on dedicated machines                |
|  [06]   | Address layout                   | `Linux`  | `MaybeReenterWithoutASLR` as the first call of `run_main`                            |
|  [07]   | Machine state between sessions   | Both     | Timing compared only inside one paired session                                       |
|  [08]   | Code placement of hot loops      | Both     | `[[gnu::noinline, gnu::aligned(128)]]` case bodies, aligned rebuild before a verdict |

`pmset -g therm` prints no thermal level on Apple Silicon, so `run_main` reads `thermalState` and the power source and refuses a measured run outside `NSProcessInfoThermalStateNominal` on AC power. Row [08] follows libc++'s `TEST_ALIGN_BENCHMARK` (`aligned(128), noinline`), which fixes where a function starts and leaves its loops free to move. Eigen rebuilds both variants with `-falign-functions=64 -falign-loops=16`, then `-falign-loops=64`, and reads a difference that follows the alignment as placement.

## [04]-[MEASUREMENTS]

Each metric has one source and one gate budget, which `decode.ts` reads from its name:

| [INDEX] | [METRIC]                               | [SOURCE]                                   | [BUDGET]        | [HOSTS]                 |
| :-----: | :------------------------------------- | :----------------------------------------- | :-------------- | :---------------------- |
|  [01]   | `real_time`, `cpu_time`                | Google Benchmark timer, in `time_unit`     | Latency         | Paired session alone    |
|  [02]   | `items_per_second`, `bytes_per_second` | `SetItemsProcessed`, `SetBytesProcessed`   | Latency, higher | Paired session alone    |
|  [03]   | `allocs_per_iter`                      | `MemoryManager` pass                       | Zero tolerance  | Every host              |
|  [04]   | `total_allocated_bytes`                | `MemoryManager` pass, per memory iteration | Ceiling         | Every host              |
|  [05]   | `max_bytes_used`                       | Peak live bytes of the memory pass         | Ceiling         | Every host              |
|  [06]   | `net_heap_growth`                      | Zone bytes in use (macOS), frees (Linux)   | Zero tolerance  | Every host              |
|  [07]   | `instructions_per_iter`                | `ri_instructions`, or `perf_event_open`    | Instructions    | Bare metal, Linux arm64 |
|  [08]   | `cycles_per_iter`, `ipc`, `p_ipc`      | `ri_cycles`, `ri_pcycles`                  | Latency         | Bare metal              |
|  [09]   | `energy_nj_per_iter`                   | `ri_energy_nj`                             | Latency         | Bare metal              |
|  [10]   | `interval_max_phys_footprint_bytes`    | `ri_interval_max_phys_footprint`           | Ceiling         | Bare metal              |
|  [11]   | `gpu_execute_ms`, `mpix_per_sec`       | `GPUStartTime` and `GPUEndTime`, pixels    | Latency         | Paired session alone    |

Names `decode.ts` reads:
- `_bytes` sets a ceiling in bytes, and `_ns`, `_us`, `_ms`, and `_s` set a time unit
- Names holding an `instructions` token take that budget, and `ipc`, `pcore_ratio`, and `mpix_per_sec` take `METRICS` rows
- `_per_iter` and `_per_sec` set no unit, and a name outside these rules gates as latency
- `RUN_FIELDS` lacks `memory_iterations`, so it gates as latency until the set lists it

Allocation rules:
- `allocs_per_iter` divides allocations by `memory_iterations`, and a steady-state case holds it at 0
- `total_allocated_bytes` and `net_heap_growth` total `min(16, iterations)` iterations, so `decode.ts` divides them by `memory_iterations`
- Interposer and zone counts cover every thread of the process, and a case with library threads (OIDN, Dispatch) names them in its oracle

Counter rules:
- `rusage` counts cover the whole process and every exception level, and the `proc_pid_rusage` calls inside each pause add to them
- `thread_selfcounts` reads the calling thread alone, which suits single-threaded cases
- Instruction counts follow code, input, and kernel work the process triggers (page faults, syscalls), and spin waits add counts under contention
- Recount accumulates instructions and cycles on non-virtualized machines alone, so `Pmu_scope` publishes no CPI counter where `ri_cycles` stays 0
- `phys_footprint_bytes` and `lifetime_max_phys_footprint_bytes` hold process history, which interleaving reorders, and stay out of the gate
- `interval_max_phys_footprint_bytes` covers one case once `Pmu_scope` calls SPI `proc_reset_footprint_interval` at each window start
- `kpep` events (`BRANCH_MISPRED_NONSPEC`, `L1D_CACHE_MISS_LD`, `INST_SIMD_ALU`) read through `kpc_get_thread_counters` in a `ProfilerManager` pass
- `kpep` setup runs `kpep_db_create`, `kpep_config_add_event`, `kpc_force_all_ctrs_set`, `kpc_set_config`, and `kpc_set_thread_counting` once, as root
- `kpep` event names come from `/usr/share/kpep/<cpu>.plist` for the running `hw.cpufamily`
- Linux `perf_event_open` groups events under one leader with `exclude_kernel` set, as Highway's `perf_counters.cc` does
- Linux reads `PERF_FORMAT_TOTAL_TIME_ENABLED` and `PERF_FORMAT_TOTAL_TIME_RUNNING` to scale multiplexed counts
- GPU cases read time from completed command buffers, and overlapping frames take the span from earliest `GPUStartTime` to latest `GPUEndTime`
- I/O cases (`.3dm` archives, EXR) report `bytes_per_second` over a file the fixture wrote outside the loop, and name a cold page cache

Counter access by host:

| [INDEX] | [HOST]                        | [PROCESS]            | [PMU]                                                               |
| :-----: | :---------------------------- | :------------------- | :------------------------------------------------------------------ |
|  [01]   | `macbook-hosts`, Apple M4 Max | `rusage` CPI, energy | `kpep` as root                                                      |
|  [02]   | `xcode-27`, hosted macOS VM   | CPI reads 0          | None, `kpc` reports no counters                                     |
|  [03]   | `ubuntu-26.04`, hosted x86-64 | None                 | No core PMU on most AMD EPYC guests, software events alone          |
|  [04]   | `ubuntu-26.04-arm`, hosted    | None                 | Instructions, cycles, branches after `kernel.perf_event_paranoid=2` |

Hosted macOS and x86-64 rows hold no counter a gate can read, and Ubuntu's default `perf_event_paranoid` 4 refuses an unprivileged open on arm64. A Linux counter missing on a VM fails the case, never reading as 0.

Use `cpp:metal` for GPU counter sample buffers and pass timestamps. Use `xcrun xctrace record --template 'CPU Counters'`, `'Processor Trace'`, or `'Metal System Trace'` to explain a regression the gate found.

## [05]-[INTEGRATION]

`@rasm/nx-cpp` infers target `bench` for a project holding executables that reach `benchmark::benchmark`, in presets with build type `Release` (`release`, `xcode`):
- `nx bench <project> -c xcode` configures, builds the project's targets, runs each executable, decodes its JSON, and applies the gate
- Configuration `smoke` passes `--benchmark_dry_run=true`, running every case for one iteration, oracles included, and records nothing
- Configuration `update` records the candidate as the baseline, refused where the ratchet finds a loosened median, P90, or zero
- Arguments after `--` reach the executable (`--benchmark_filter`), and the gate refuses them outside `smoke`, as a baseline covers one whole run
- Projects take tag `bench:host` where an executable links Metal, AppKit, app frameworks, or `hostPackages` (`rhino_sdk_cpp`), else `bench:headless`
- `plugin.ts` writes `metadata.host` `metal` from hosted tests alone, so a benchmark-only hosted project carries none, and `host_benchmarks` misses it

`decode.ts` turns Google Benchmark JSON into a `Suite`:
- Rows group by `run_name`, each repetition row is one sample, and aggregate rows (`_mean`, `_median`, `_stddev`, `_cv`) drop
- Each finite numeric field outside `RUN_FIELDS` becomes a metric, and a metric missing from one repetition fails the case
- Times scale to nanoseconds from `time_unit`, and a row with `error_occurred` or `skipped` fails the suite
- Host facts take `context.date` and `num_cpus` alone, and `caches`, `mhz_per_cpu`, `aslr_enabled`, `load_avg`, and custom context belong in `host`

Gate model, by what a metric depends on:
- Count metrics (allocations, instructions) depend on code and input alone, so stored samples of one host identity gate them on every run
- Timing depends on machine state, which differs between laptop sessions and across hosted CPU models, so stored timing decides nothing
- Timing verdicts come from one paired session, with baseline and candidate builds alternating invocations and the baseline rerun in every pair
- Screening against stored timing and rerunning only on a `revert` leaves false negatives unchecked, as a slow stored session hides a real regression

Paired configuration `paired`, which `executor.ts` adds beside `smoke` and `update`:
- Baseline sources come from `git archive <merge-base>` into `.artifacts/cmake/paired/<commit>/`, as libc++'s `test-at-commit` does
- Baseline builds take the candidate's preset and stay cached per commit
- Margin `δ` is the throughput loss a verdict tolerates, a policy value with Eigen's default of 3.5%
- Pilots of 10 repetitions per build set repetitions `m` to at least 10 and at least `(7 · cv / δ)²`, with the larger `_cv`
- Six pairs run, alternating which build runs first, each invocation with `--benchmark_repetitions=m` and random interleaving
- Each case's time `t` is the median of its repetitions in one invocation, and `S = t_baseline / t_candidate` per pair
- Sorted ratios give the interval `[S(1), S(6)]`, 96.9% coverage; an inconclusive first round runs 24 fresh pairs once, with `[S(6), S(19)]`
- `U < 1 − δ` reverts, `L > 1` keeps, and the remaining verdicts pass with the interval written to the ledger
- Each invocation is one round of `Suite.rounds`, which `gate.compare` already accepts from the Rust `paired` profile
- `Sample.compareRounds` resamples each side's rounds apart, so the pair-index interval above is a `Policy` addition
- Sample counts follow Eigen's `paired.py` rule: no pair dropped, no pair added after a verdict, an A/A control with one build twice when bias appears

Ledger `tests/benchmarks/ledger/decision.tsv` records decisions, and stored samples sit in `tests/benchmarks/baselines/`:
- Rows hold `timestamp`, `commit`, `suite`, `benchmark`, `metric`, `baseline`, `candidate`, `delta_pct`, `p_value`, `decision`, `variable`, `notes`
- `decision` is `keep` for an improvement, `revert` for a regression, and `unchanged` otherwise, with the regression reason in `notes`
- Google Benchmark JSON repetition rows are the raw-sample export, and baselines hold count metrics alone once timing gates through `paired`
- Baseline paths key platform, architecture, and GPU, and count baselines need CPU model and compiler identity in that key

Gate thresholds `executor.ts` sets:

| [INDEX] | [THRESHOLD]                | [VALUE] | [APPLIES]                                                           |
| :-----: | :------------------------- | :-----: | :------------------------------------------------------------------ |
|  [01]   | `alpha`                    |  0.05   | Mann-Whitney U test, Benjamini-Hochberg at 10 or more timed metrics |
|  [02]   | `minDeltaRatio`            |  0.05   | Median shift a timed regression must exceed                         |
|  [03]   | `instructionMinDeltaRatio` |  0.01   | Median shift an instruction regression must exceed                  |
|  [04]   | `noiseFloorNs`             |   50    | Absolute shift below which a latency change counts as none          |
|  [05]   | `tailRatio`                |   0.1   | P90 shift with a bootstrap interval above 0                         |
|  [06]   | `allocTolerance`           |    0    | Relative slack on ceiling metrics                                   |
|  [07]   | `allocToleranceBytes`      |    0    | Absolute byte slack on ceiling metrics                              |

CI jobs the rebuild adds, as `ci.yml` runs no `bench` target today:
- `C++ · Linux` on `ubuntu-26.04` runs `nx bench <project> -c smoke` on affected headless projects, proving every case runs and its oracle holds
- Job `C++ counters · Linux arm64` on `ubuntu-26.04-arm` sets `kernel.perf_event_paranoid=2` and gates headless count metrics per pull request
- `host-tests.yml` builds and checks `bench:host` projects on `macbook-hosts`, and runs `paired` there on dispatch for host and headless suites alike
- Hosted macOS (`xcode-27`) runs `smoke` alone, as its VM exposes no counters and timing verdicts belong to `macbook-hosts`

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

GPU cases pass GPU time to the timer and report submission as a counter:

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
|  [03]   | Benchmark of vendor code (`ON_RTree`, `ON_NurbsCurve`)   | Benchmark of the Rasm entry calling it                                    |
|  [04]   | Redeclared internal function                             | Declared entry (`rasm_rhino_points_morph`, `scene::prepare`)              |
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

`runner.hpp` `measure` loops on `KeepRunning()`, pauses each iteration for its reset, and calls `ClobberMemory`, which rows [06] and [07] replace. `graphics/denoising` passes `completed_at - start` to `SetIterationTime` and sums GPU intervals of pipelined frames, which rows [08] and [09] replace.

## [07]-[TARGETS]

Each row names a production entry, the suite file holding it, and what it measures. `data/handles` builds headless in `release` and `xcode`, and Rhino and Metal suites build in `xcode` with their host present:

| [INDEX] | [FILE]                            | [BENCHMARK]                                     | [MEASURES]                                        |
| :-----: | :-------------------------------- | :---------------------------------------------- | :------------------------------------------------ |
|  [01]   | `data/handles/find.cpp`           | `handles/find/{sequential,shuffled}`            | `Pool::find` over 64 to 262144 handles            |
|  [02]   | `data/handles/find.cpp`           | `handles/find/stale/percent:{0,10,50}`          | `Pool::find` refusing stale generations           |
|  [03]   | `data/handles/find.cpp`           | `handles/find/cold`                             | `Pool::find` after `Cache_evictor`                |
|  [04]   | `data/handles/churn.cpp`          | `handles/add_remove/{sequential,shuffled}`      | `Pool::add` and `Pool::remove` through free slots |
|  [05]   | `data/handles/entries.cpp`        | `handles/entries/occupancy:{10,50,90}`          | `Pool::entries` past vacated slots                |
|  [06]   | `rhino/interactive/evaluation.mm` | `interactive/evaluate/{arithmetic,trig_placed}` | `scene::evaluate`, 16 to 4096 operations          |
|  [07]   | `rhino/interactive/evaluation.mm` | `interactive/prepare/{static,animating}`        | `scene::prepare` per frame, 50 to 5000 parts      |
|  [08]   | `rhino/interactive/checks.mm`     | `interactive/validate_list_rows`                | `validate_list_rows` and `prepare_list_parts`     |
|  [09]   | `rhino/interactive/lists.mm`      | `interactive/values_set`                        | `rasm_rhino_display_list_values_set` per update   |
|  [10]   | `rhino/interactive/picking.mm`    | `interactive/pick/{perspective,parallel}`       | `scene::pick` over 200 to 20000 primitives        |
|  [11]   | `rhino/modeling/morphs.mm`        | `modeling/points_morph/{bend,flow,lattice}`     | `rasm_rhino_points_morph` over 10³ to 10⁶ points  |
|  [12]   | `rhino/modeling/cages.mm`         | `modeling/cage_refine/side:{4,8,16}`            | `rasm_rhino_cages_cage_refine`                    |
|  [13]   | `rhino/viewport/depth_image.mm`   | `viewport/depth_image_render`                   | Depth rows at 512² and 1920×1080                  |
|  [14]   | `rhino/document/text_outlines.mm` | `document/text_meshes_read`                     | Glyph meshes per length and tolerance             |
|  [15]   | `rhino/events/watchers.mm`        | `events/deliver_to`                             | `Watcher::deliver_to`, 1 to 64 subscribers        |
|  [16]   | `graphics/denoising/execute.mm`   | `denoising/execute/{fast,balanced}`             | GPU span per resolution                           |
|  [17]   | `graphics/denoising/execute.mm`   | `denoising/commit/{fast,balanced}`              | CPU submission of the same request                |
|  [18]   | `graphics/denoising/frames.mm`    | `denoising/pipelined/frames:2`                  | End-to-end latency of 2 frames in flight          |

Zero-allocation rows: [01] to [06] hold `allocs_per_iter` at 0, and `scene::evaluate` carries `[[clang::nonallocating]]`, which the case confirms at run time.

Why each group exists:
- `data/handles` resolves every C ABI handle, and a regression multiplies across each Rhino, Swift, and .NET call
- Evaluation, preparation, and picking run per frame and per pointer event in Rhino's display pipeline
- `prepare` reaches `cache_digest_of`, `curve_through`, `fill_of`, `resolve_look`, and label placement
- Values updates cross the C ABI from Swift and .NET on every animation step
- Morphs, cages, depth images, and text meshes scale with document size on user commands, and their complexity fit decides more than a constant
- Event delivery runs on every document change, and its cost per subscription bounds plug-in count
- Denoising sets frame time of interactive render previews, and its 3 intervals regress for unlike causes

Paths without a case, and the reason:
- Gesture solving (`solve_motion`, `attract`) runs inside `rasm_rhino_input_list_drag` on a live document, and needs an internal header declaring it
- `graphics/shading`, `graphics/imaging`, and `graphics/vector` define functions under `__METAL_VERSION__` alone, for GPU suites to dispatch
- `simple_array_of` copies a span into `ON_SimpleArray`, a copy its callers' cases already hold

## [08]-[SOURCES]

Rasm:
- `products/developer/nx/cpp/executors/bench/{executor,decode,schema}.ts`, `products/developer/nx/cpp/{plugin,executable-targets}.ts`
- `products/developer/nx/rust/executors/bench/{executor,paired}.ts`
- `libs/typescript/developer/nx/benchmark/{gate,policy,ratchet,sample,suite}.ts`, `libs/typescript/developer/nx/workspace.ts`
- `tests/support/cpp/bench/*`, `tests/support/cpp/rhino/CMakeLists.txt`, `tests/benchmarks/cpp/**`, `tests/benchmarks/ledger/decision.tsv`
- `.github/workflows/{ci,host-tests}.yml`, `.github/ci.jq`, `nx.json`, `.clang-tidy`, `.config/cmake/package.cmake`, `CMakePresets.json`, `vcpkg.json`
- `libs/cpp/**` headers and implementation files named in [07]-[TARGETS]

Packages:
- Google Benchmark `include/benchmark/*.h`, `src/{benchmark,benchmark_runner,benchmark_api_internal,json_reporter}.cc`, `tools/gbench/report.py`
- Google Benchmark `docs/{user_guide,reducing_variance,random_interleaving}.md`, `.github/workflows/build-and-test-perfcounters.yml`
- `microsoft/vcpkg` `ports/benchmark/{vcpkg.json,portfile.cmake}`
- `martinus/nanobench` `src/include/nanobench.h`, Catch2 `docs/benchmarks.md`, KDE `heaptrack` `README.md`
- XNU `doc/observability/recount.md`, `bsd/sys/resource_private.h`
- SDK headers `sys/resource.h`, `Foundation/NSProcessInfo.h`, `IOKit/ps/IOPowerSources.h`
- `/usr/share/kpep/<cpu>.plist`, `xcrun xctrace list templates`

Projects:
- `llvm/llvm-project`: `libcxx/test/{benchmarks/**,support/test_macros.h}`, `libcxx/utils/{compare-benchmarks,test-at-commit}`, `libc/benchmarks/`
- `google/highway`: `hwy/nanobenchmark.cc`, `hwy/robust_statistics.h`, `hwy/perf_counters.cc`
- `simdjson/simdjson`: `benchmark/dom/{perfdiff.cpp,checkperf.cmake}`, `.github/workflows/ubuntu24-checkperf.yml`
- `abseil/abseil-cpp`: `absl/container/internal/{raw_hash_set_benchmark,raw_hash_set_probe_benchmark}.cc`, `absl/container/btree_benchmark.cc`
- `fmtlib/format-benchmark`: `src/int-benchmark.cc`, `CMakeLists.txt`
- `libeigen/eigen`: `benchmarks/**`, `benchmarks/paired.py`, `.agents/benchmarking.md`
- `AcademySoftwareFoundation/OpenImageIO`: `src/include/OpenImageIO/benchmark.h`, `src/libutil/benchmark.cpp`
- `blender/blender`: `tests/performance/`, `source/blender/blenlib/BLI_timeit.hh`
- Hosted-runner counter reports: `darthunix/tessera#91`, `lmmx/mibz2#87`, `tomyan/vapors#612`, `actions/runner-images#11689`
