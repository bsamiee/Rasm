# [CPP_BENCHMARKS]

Guide to C, C++, and Objective-C++ benchmarks under `tests/benchmarks/cpp/`.

## [01]-[PACKAGES]

Google Benchmark runs every case, and each other row supplies a count or a name:

| [INDEX] | [PACKAGE]                          | [ROLE]                                                  | [HOSTS]           |
| :-----: | :--------------------------------- | :------------------------------------------------------ | :---------------- |
|  [01]   | Google Benchmark                   | Runner, timer, JSON export                              | All               |
|  [02]   | `cpptrace`                         | Function names of allocation call sites                 | All               |
|  [03]   | `glaze`                            | JSON of metric classes, notes, and counting environment | All               |
|  [04]   | `xxhash`                           | `digest` of results and call site keys                  | All               |
|  [05]   | `magic_enum`                       | Size of `Reading`, names of host states                 | All               |
|  [06]   | `thread_selfcounts`                | Instructions, cycles, and energy of the case's thread   | Bare-metal Darwin |
|  [07]   | `proc_pid_rusage` `RUSAGE_INFO_V6` | Physical footprint growth of one interval               | Darwin            |
|  [08]   | `perf_event_open`                  | Instructions, cycles, branch and cache misses           | Linux with a PMU  |
|  [09]   | Interposer library                 | Allocations, lock contention, Objective-C messages      | Darwin, Linux     |
|  [10]   | Templates of `xctrace`             | Trace of one case a comparison reported                 | Xcode             |

Manifest feature `benchmark` installs the first five, and `.config/cmake/ports/benchmark` pins Google Benchmark to a commit.

Rejected packages:

| [INDEX] | [PACKAGE]                           | [REASON]                                             |
| :-----: | :---------------------------------- | :--------------------------------------------------- |
|  [01]   | `nanobench`                         | Counters on Linux alone                              |
|  [02]   | Catch2 `BENCHMARK`                  | No counter or manual time                            |
|  [03]   | `--benchmark_perf_counters`         | No `libpfm` port in vcpkg, no macOS counters         |
|  [04]   | `MemoryManager`, `ProfilerManager`  | Extra passes inside the timed process                |
|  [05]   | Google Benchmark `tools/compare.py` | Prints without failing, runs each build in one block |
|  [06]   | `heaptrack`, Valgrind               | No arm64 macOS build                                 |

## [02]-[LAYOUT]

Suites mirror library packages, one executable per library target:

```text
tests/benchmarks/cpp/
  <category>/<package>/          # libs/cpp/<category>/<package>/
    CMakeLists.txt               # guard, add_executable(<library target>-bench), links
    main.cpp | main.mm           # register_benchmarks alone
    <operation>.cpp | .mm        # cases of one operation family and their fixtures
tests/support/cpp/
  bench/                         # rasm-bench: runner, oracle, counts, call sites
  metal/                         # GPU cases and their metrics
  rhino/                         # rasm-rhino-bench: Rhino SDK links
```

- Executables take the library target name with `-bench` (`rasm-handles-bench`), which the executor reads as suite name
- `CMakeLists.txt` returns before `project()` where manifest feature `benchmark` is unselected or a linked target is absent
- Root `CMakeLists.txt` adds each suite under `[BENCHMARKS]` after `[SUITES]`
- Cases call a symbol a header declares, a C ABI function or an internal header member
- Functions a `.mm` file alone defines are measured through their declared caller

Benchmark names are baseline and ledger keys, spelled from code names:
- Names take `<package>/<operation>[/<variant>]` in `snake_case`, the operation being the function a case calls (`handles/find/shuffled`)
- Parameters take `ArgName` or `ArgNames`, and a run reads `handles/find/shuffled/count:16384`
- Variants a template parameter selects become a name segment, and Metal cases take `<area>/<kernel family>/<variant>`
- Fixture builders take `<input>_of`, oracles `expected_<result>`, seeds `<package>_seed`, and user counters the names of `docs/benchmarks/gate.md`

## [03]-[WORKLOADS]

Cases name an event a person waits on (mouse move, drag step, camera turn, settled frame, opened file, rendered frame) and run what the product runs for it, once per iteration:
- Work no product waits on has no case: vendor code, error paths, probe modes, invented parameters
- Measured operations are production code a caller pays for, never one `switch` or one field read
- Work repeated per part, event, or frame has no static check, so its case gates evaluations, lookups, and draws per event through `Count`
- Inputs take production shapes: display lists a Swift or .NET caller publishes, real text and drawings, frames at 1920x1080 and 3840x2160
- Operation mixes keep production ratios, and size distributions come from a recording
- Distributions that change the path (clustered, shuffled, stale) name their case
- Expected values come from a closed formula, the fixture, or another program
- Oracles that call the measured function, or compare a run with its own earlier output, pass on garbage
- `ON_DepthImage` shades each pixel a triangle touches with depth from inside that triangle, so a shared edge takes the nearer edge's depth
- Depth oracles accept the surface's depth range over each pixel's footprint, as the center depth fails on every triangle edge
- Sizes cross the cache levels JSON `context.caches` records, one inside each and one past the last
- Fixtures come from `Deterministic_lcg` with a fixed seed mixed with the size, and every process measures identical input
- GPU cases measure CPU submission, GPU execution, and end-to-end latency as separate names

## [04]-[CASES]

Authors state a workload, its sizes, and its expected result. `bench::add` builds the fixture, keeps it opaque to the compiler, loops, compares the last result with `expected`, and reports throughput and complexity:

```cpp
auto bench::register_benchmarks() -> void {
    add(Case{
        .name = "scene/pointer_move",
        .sizes = {.argument = "parts", .values = {64, 4'096, 262'144}},
        .prepare = [](std::size_t parts) static { return Scene{recorded_parts(parts)}; },
        .run = [](Scene& scene) static { return scene.move_pointer(); },
        .expected = [](const Scene& scene) static { return scene.recorded_hit(); },
        .counts = [](const Scene& scene) static { return std::vector{Count{"evaluations", [&scene] { return scene.evaluations(); }}}; },
    });
}
```

`Count::read` returns a `std::uint64_t` total that only rises, held by a test double, a callback a case passes in, or production code:
- Counts publish per iteration from the counting process and compare exactly, one added evaluation being a regression
- Counts exclude refills, and `describe` needs no entry for them
- Allocations need no `Count`, as every case reports `alloc_count` with its call sites

`add` returns `benchmark::Benchmark&`, which takes every Google Benchmark setting (`Threads`, `UseRealTime`, `Setup`). Cases `add` cannot express use these members:

| [INDEX] | [MEMBER]                                            | [USE]                                                                  |
| :-----: | :-------------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `Case.counts`                                       | Function from fixture to `std::vector<Count>`                          |
|  [02]   | `measure(state, run, refill...)`                    | Cases written against `benchmark::State`, refills outside the interval |
|  [03]   | `measure(state, counts, run, refill...)`            | Same with a `std::vector<Count>`                                       |
|  [04]   | `measure_batch(state, n, run, refill...)`           | One pause per `n` operations, counts after `n`                         |
|  [05]   | `measure_gpu(state, submit)`                        | `submit` returns GPU seconds or an error, CPU wall time beside them    |
|  [06]   | `verify_oracle(state, expected, actual)`            | Values and enumerators of one type                                     |
|  [07]   | `verify_oracle(state, expected, result)`            | `std::expected` result, its refusal becoming the case's error          |
|  [08]   | `verify_oracle(state, expected, actual, tolerance)` | Floating-point results                                                 |
|  [09]   | `digest(range)`                                     | XXH3 of a contiguous range of trivially copyable values                |
|  [10]   | `describe(owner, metrics)`                          | Class of each other counter a suite adds                               |
|  [11]   | `Cache_evictor`                                     | Cold-cache cases, named `cold`                                         |

Cases that consume their input restore it in a refill, outside time and counts:

```cpp
auto drain(benchmark::State& state) -> void {
    const auto commands = static_cast<std::size_t>(state.range(0));
    auto queue = recorded_queue(commands);
    const auto drained = measure(state, [&] { return queue.drain(); }, [&] { queue = recorded_queue(commands); });
    verify_oracle(state, commands, drained);
}
```

GPU cases register with `UseManualTime()` and check pixels against a frame another renderer drew:

```cpp
auto frame(benchmark::State& state) -> void {
    auto renderer = Renderer{recorded_scene(), state.range(0), state.range(1)};
    measure_gpu(state, [&] { return renderer.submit().transform(&Commit::gpu_seconds); });
    verify_oracle(state, digest(reference_pixels(state.range(0), state.range(1))), digest(renderer.pixels()));
}

benchmark::RegisterBenchmark("renderer/frame", frame)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160})->UseManualTime();
```

Mistakes the members accept:
- Fixed `Iterations(n)` hides warmup
- One size or one distribution hides the curve
- Internal functions declared again in a suite measure a copy
- Dropped outliers hide regressions
- Timer ticks last 41.67 ns on Apple silicon, so a manual CPU interval lasts 10 us or longer
- File cases report bytes per second and name a cold or warm page cache

## [05]-[MEASUREMENTS]

Runs read counts and time in separate processes, as counting slows the code it counts:

| [INDEX] | [PROCESS] | [READS]                                                                                     |
| :-----: | :-------- | :------------------------------------------------------------------------------------------ |
|  [01]   | Plain     | `instructions`, `cycles`, `energy_nj`, `branch_misses`, `cache_misses`, `wall_ns`, `cpu_ns` |
|  [02]   | Counting  | `alloc_*`, `live_bytes`, `peak_bytes`, `footprint_bytes`, `lock_contention`, `objc_*`       |

Counting processes run the same executable under the environment JSON `context.counting_environment` states.

- `Measurement` subtracts the cost of its own reads and everything a refill does
- `alloc_count` covers every thread, and a steady-state case holds it at 0
- `thread_selfcounts` and `perf_event_open` read the case's thread alone
- `objc_msg_send` counts messages sent through the runtime entry points the interposer replaces
- `instructions` are absent on virtual machines, where hardware counters read 0
- Libraries handing work to a pool (`dispatch_apply`) count only the share their calling thread runs, which changes with size
- Instruction growth of such a case states no complexity
- Allocation call sites hold up to four frames from the function that asked, with functions inlined into them resolved by debug information
- Linux and Windows call sites need frame unwinding data of each module on the stack

Repetitions on an efficiency core, across a thermal change, or through a counter loss hold `invalid` 1. Decoding drops their time and prints why, and keeps their counts.

Every counter needs a class, as decoding refuses a counter no `describe` call or `Count` names. `Metric` names can be globs (`*_ns`):

| [INDEX] | [FIELD]    | [VALUES]                                                                               |
| :-----: | :--------- | :------------------------------------------------------------------------------------- |
|  [01]   | `budget`   | `latency`, `instructions`, `ceiling`, `zero_tolerance`                                 |
|  [02]   | `sampling` | `sampled`, `exact`, `context` for facts no comparison reads                            |
|  [03]   | `polarity` | `lower`, `higher`                                                                      |
|  [04]   | `unit`     | `nanoseconds`, `nanojoules`, `bytes`, `megapixels_per_second`, absent for plain counts |

Use `docs/benchmarks/metal.md` for GPU timing rules.

## [06]-[COMPARISONS]

Use `docs/benchmarks/gate.md` for metric classes, statistics, and tolerances.

`@rasm/nx-cpp` infers target `bench` for projects with executables that reach `benchmark::benchmark`, in presets of build type `Release`:

| [INDEX] | [COMMAND]                              | [COMPARES]                                                     |
| :-----: | :------------------------------------- | :------------------------------------------------------------- |
|  [01]   | `nx bench <project>`                   | Counts with the committed baseline, or with the parent commit  |
|  [02]   | `nx bench <project> -- <runner flags>` | Counts of the selected cases with the parent commit            |
|  [03]   | `nx bench <project> -c paired`         | Time with the merge base of `baseRef`, both builds run in turn |
|  [04]   | `nx bench <project> -c update`         | Records counts as the baseline, refusing looser ones           |
|  [05]   | `nx bench <project> -c smoke`          | Nothing, each case running once with its oracle                |

- Runs without a baseline print its missing path and compare with `HEAD` where files are uncommitted, else with `HEAD^`
- Base builds come from `git archive` of their commit, cached per commit, with their own harness
- Harness changes that move a count show in each suite's comparison with the parent commit
- Comparisons measure the whole suite once, 3 pairs under `paired`, and measure again only cases that moved beyond tolerance
- Second measurements take the rounds gate.md [03] requires for the metrics they test
- Regressions print their cases, metrics, shift, interval, and each call site whose allocations changed, by function name
- `paired` refuses battery power, Low Power Mode, and any thermal state but nominal
- Measured runs refuse Metal validation, capture, and HUD variables
- Projects take tag `bench:host` where an executable links Metal, AppKit, or a host package, else `bench:headless`
- Rhino cases reaching documents, render windows, event watchers, or the geometry kernel a running Rhino installs decline outside one
- Kernel calls include mesh clash search behind `ON_GetMeshMeshClosestPoint` and outline meshing behind `ON_Outline::GetOutlineMesh`
- Cases calling openNURBS alone (morphs, cages, depth scenes) run in the plain executable

Use `xcrun xctrace record --template 'CPU Counters'`, `'Processor Trace'`, or `'Metal System Trace'` to explain a regression in time.

Noise sources and their handling:

| [INDEX] | [SOURCE]                         | [HANDLING]                                                                               |
| :-----: | :------------------------------- | :--------------------------------------------------------------------------------------- |
|  [01]   | Scheduling onto efficiency cores | User-interactive QoS, time dropped below 98% of cycles on performance cores              |
|  [02]   | Thermal change                   | Time of the repetition dropped                                                           |
|  [03]   | Load from other processes        | Counts gate alone, time compared in alternating processes                                |
|  [04]   | Frequency scaling                | `cpupower frequency-set --governor performance` on dedicated Linux hosts                 |
|  [05]   | Address layout                   | `MaybeReenterWithoutASLR` on Linux                                                       |
|  [06]   | Code placement of hot loops      | `[[gnu::aligned(128)]]` case bodies, `-falign-loops=64` in both builds for a small shift |
