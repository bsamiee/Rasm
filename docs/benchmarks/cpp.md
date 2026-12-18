# [CPP_BENCHMARKS]

C, C++, and Objective-C++ suites under `tests/benchmarks/cpp/` run Google Benchmark through harness `rasm-bench`. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names.

## [01]-[PACKAGES]

Manifest feature `benchmark` installs every package, and overlay port `.config/cmake/ports/benchmark` pins Google Benchmark to a commit:

| [INDEX] | [PACKAGE]        | [ROLE]                                         |
| :-----: | :--------------- | :--------------------------------------------- |
|  [01]   | Google Benchmark | Runner, timer, JSON export                     |
|  [02]   | `cpptrace`       | Function names of allocation call sites        |
|  [03]   | `glaze`          | JSON of metric classes and counting conditions |
|  [04]   | `xxhash`         | Digests of results, keys of call sites         |
|  [05]   | `magic_enum`     | Names of enumerators                           |

Rejected packages:

| [INDEX] | [PACKAGE]                          | [REASON]                                  |
| :-----: | :--------------------------------- | :---------------------------------------- |
|  [01]   | `nanobench`                        | Counters on Linux alone                   |
|  [02]   | Catch2 `BENCHMARK`                 | No counter or manual time                 |
|  [03]   | `--benchmark_perf_counters`        | No `libpfm` port in vcpkg, none on macOS  |
|  [04]   | `MemoryManager`, `ProfilerManager` | Extra passes inside the timed process     |
|  [05]   | `tools/compare.py`                 | Never fails, runs each build in one block |
|  [06]   | `heaptrack`, Valgrind              | No arm64 macOS build                      |

## [02]-[LAYOUT]

```text
tests/benchmarks/cpp/
  <category>/<package>/          # libs/cpp/<category>/<package>/
    CMakeLists.txt               # guard, add_executable(<library target>-bench), links
    main.cpp | main.mm           # register_benchmarks
    <operation>.cpp | .mm        # cases of one operation family and their fixtures
tests/support/cpp/
  bench/                         # rasm-bench: runner, oracle, metrics, seeded generator
  metal/                         # rasm-bench-metal: GPU cases and pipeline metrics
  rhino/                         # rasm-rhino-bench: Rhino SDK links
```

- `CMakeLists.txt` returns early where a harness or library target is absent, as with feature `benchmark` unselected
- Root `CMakeLists.txt` adds each suite under `[BENCHMARKS]`
- Cases take `<package>/<operation>[/<variant>]` in `snake_case`, and `ArgName` names each parameter (`handles/find/shuffled/count:16384`)
- Functions a `.mm` file alone defines are measured through their declared caller

## [03]-[CASES]

`tests/support/cpp/bench/runner.hpp` and `oracle.hpp` hold what a case calls:
- `measure` and `measure_batch` keep refills of consumed input outside time and counts
- `verify_oracle` fails a case with a wrong last result, a refused `std::expected` included
- `Count` reads a rising total a test double or callback keeps and compares it exactly
- Every other added counter needs a `Metric` passed to `describe`, as decoding refuses an undescribed one
- `Metric` budget `latency`, `instructions`, `ceiling`, or `zero_tolerance` picks its threshold, and sampling `context` leaves it ungated
- `Deterministic_lcg` seeds fixtures, and `Cache_evictor` empties caches for cases named `cold`

GPU cases hand `tests/support/cpp/metal/runner.hpp` a `Gpu_workload` of alternating frames with differing digests:
- Runner warms until GPU time of neighboring 8-sample windows agrees, then keeps 2 submissions in flight
- Last frame must match its digest from a submission made alone
- Cases use `UseManualTime()`, with `ArgNames({"width", "height"})` as size
- `ON_DepthImage` shades a pixel from inside the triangle touching it, so depth oracles accept the range over each pixel's footprint

Rhino cases reaching documents, render windows, or geometry a running Rhino installs decline outside one, and openNURBS cases run anywhere.

## [04]-[RUNS]

`@rasm/nx-cpp` infers `bench` from executables linking `benchmark::benchmark` in presets of build type `Release` (`release`, `xcode`), each preset a configuration:
- Runs without a baseline or with runner flags compare counts with `HEAD` where files are uncommitted, else with `HEAD^`
- Comparisons measure a suite once, then again for cases past tolerance alone
- Regressions print call sites with changed allocations by function name
- Measured runs refuse `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION`, `MTL_CAPTURE_ENABLED`, and `MTL_HUD_ENABLED`
- `paired` refuses battery power, Low Power Mode, and raised thermal state
- Repetitions on an efficiency core, across a thermal change, or without counters lose their time and keep their counts

Each run starts one process for time and a second under `context.counting_environment` for counts, as counting slows measured code:

| [INDEX] | [PROCESS] | [METRICS]                                                                                                            |
| :-----: | :-------- | :------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Plain     | `instructions`, `cycles`, `energy_nj`, `branch_misses`, `cache_misses`, `wall_ns`, `cpu_ns`                          |
|  [02]   | Counting  | `alloc_count`, `alloc_bytes`, `live_bytes`, `peak_bytes`, `footprint_bytes`, `lock_contention`, `objc_*`             |
|  [03]   | GPU cases | `gpu_ns`, `encode_ns`, `cpu_wait_ns`, `gpu_stall_ns`, `gpu_allocated_bytes`, `gpu_passes`, `gpu_bytes`, `tile_bytes` |
|  [04]   | Pipelines | `pipeline_binary_bytes`, `threadgroup_bytes`                                                                         |

- `alloc_count`, `live_bytes`, and `gpu_allocated_bytes` tolerate no growth
- `instructions` count the case's thread alone, so work handed to a pool is missing from them
- `instructions` are absent on virtual machines
