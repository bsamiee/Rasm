# [CPP_BENCHMARKS]

C, C++, and Objective-C++ suites under `tests/benchmarks/cpp/` run Google Benchmark through harness `rasm-bench`. Use `docs/benchmarks/gate.md` for configurations, statistics, and metric names.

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
- Every added counter needs a `Metric` passed to `describe`, as decoding refuses an undescribed one
- `Metric` budget `latency`, `instructions`, `ceiling`, or `zero_tolerance` picks its threshold, and sampling `context` leaves it ungated
- `Deterministic_lcg` seeds fixtures, and `Cache_evictor` empties caches for cases named `cold`
- Counts the code promises (calls, passes, refreshes) are Catch2 assertions, and counters measure what a toolchain or machine decides

GPU cases hand `tests/support/cpp/metal/runner.hpp` a `Gpu_workload` of alternating frames with differing digests:
- Runner warms until GPU time of neighboring 8-sample windows agrees, then keeps 2 submissions in flight
- Last frame must match its digest from a submission made alone
- Cases use `UseManualTime()`, with `ArgNames({"width", "height"})` as size
- `ON_DepthImage` shades a pixel from inside the triangle touching it, so depth oracles accept the range over each pixel's footprint

Rhino cases reaching documents, render windows, or geometry a running Rhino installs decline outside one, and openNURBS cases run anywhere.

## [04]-[RUNS]

`@rasm/nx-cpp` infers `bench` from executables linking `benchmark::benchmark` in presets of build type `Release` (`release`, `xcode`), each preset a configuration and the first the default, beside `smoke`:
- `bench` depends on `build` of its preset, and `build` of a benchmark member defaults to that preset
- Merge-base checkouts configure the preset before Nx restores their dependency tasks
- Regressions print the workspace's allocation call sites by function name
- Measured runs refuse Metal debug, validation, capture, and HUD variables, battery power, Low Power Mode, and raised thermal state
- Repetitions on an efficiency core, across a thermal change, or without counters lose their time and keep their counts

Each round starts one process for time and a second under `context.counting_environment` for counts, as counting slows measured code:

| [INDEX] | [PROCESS] | [METRICS]                                                                                                |
| :-----: | :-------- | :------------------------------------------------------------------------------------------------------- |
|  [01]   | Plain     | `instructions`, `cycles`, `energy_nj`, `branch_misses`, `cache_misses`, `wall_ns`, `cpu_ns`              |
|  [02]   | Counting  | `alloc_count`, `alloc_bytes`, `live_bytes`, `peak_bytes`, `footprint_bytes`, `lock_contention`, `objc_*` |
|  [03]   | GPU cases | `gpu_ns`, `encode_ns`, `cpu_wait_ns`, `gpu_stall_ns`, `gpu_allocated_bytes`, `tile_bytes`                |
|  [04]   | Pipelines | `pipeline_binary_bytes`, `threadgroup_bytes`                                                             |

- `alloc_count`, `live_bytes`, and `gpu_allocated_bytes` tolerate no growth over the merge base
- `instructions` count the case's thread alone, so work handed to a pool is missing from them
- `instructions` are absent on virtual machines

## [05]-[SUITES]

Each case group names the production change that turns it red:

- `handles/find/*`: `Slot_map::find` adding an indirection or a generation check per lookup, or a slot layout spanning more cache lines (`instructions`, `cpu_ns`, `cache_misses`)
- `handles/add`, `handles/take_add`, `handles/entries`: `Slot_map` growth allocating per insert, a freed slot left unreused, or iteration visiting free slots (`instructions`, `cpu_ns`, `alloc_count`, `alloc_bytes`)
- `denoising/*`: `libs/cpp/graphics/denoising` staging a plane copy, adding an OIDN command buffer, or allocating per request (`gpu_ns`, `encode_ns`, `gpu_passes`, `gpu_allocated_bytes`)
- `imaging/{analysis,color,finish,optics,present,procedural}/*`: kernel of `libs/cpp/graphics/imaging` doing more work per pixel, spilling registers, or growing its compiled pipeline (`gpu_ns`, `pipeline_binary_bytes`, `threadgroup_bytes`)
- `vector/*`: tiled coverage of `libs/cpp/graphics/vector` binning more segments per tile, adding a pass, or enlarging tile memory (`gpu_ns`, `pass_*_ns`, `stage_*_ns`, `tile_bytes`)
- `events/deliver_to`: rhino event delivery copying, retaining, or allocating per selection change it hands a watch (`cpu_ns`, `alloc_count`, `objc_retain`)
- `interactive/display_list_*`: display list definition or value edits revalidating, copying, or resolving more rows than the edit reaches (`cpu_ns`, `instructions`, `alloc_bytes`)
- `interactive/resolve_candidates`: label declutter comparing candidates beyond its neighborhood, or allocating per resolve (`cpu_ns`, `instructions`, `alloc_count`)
- `interactive/pick`, `interactive/attract/*`: picking or magnet attraction testing every part over its spatial bounds, or evaluating a list again per query (`cpu_ns`, `instructions`, `alloc_count`)
- `modeling/morph_apply/*`, `modeling/cage_refine/*`: cage morph or refinement of `libs/cpp/rhino` evaluating the cage per point, or copying control points per call (`cpu_ns`, `instructions`, `alloc_bytes`, `peak_bytes`)
- `render/channel_read`, `render/channel_write`: render-window channel transfer converting or copying per pixel in place of one span (`cpu_ns`, `instructions`, `alloc_bytes`)
- `viewport/depth_scene_render`: depth scene rendering rebuilding its meshes or buffers per frame (`wall_ns`, `cpu_ns`, `alloc_bytes`)
