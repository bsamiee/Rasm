# [CPP_BENCHMARKS]

C, C++, and Objective-C++ suites under `tests/benchmarks/cpp/` run Google Benchmark through harness `rasm-bench`. Use `docs/benchmarks/gate.md` for configurations, statistics, and metric names.

## [01]-[PACKAGES]

Manifest feature `benchmark` installs the runner and its dependencies. The overlay pins Google Benchmark past [the fix for skipped complexity families](https://github.com/google/benchmark/pull/2365). A failed Metal or Rhino fixture can skip every size in a family. The runner must report those errors to Nx.

| [INDEX] | [PACKAGE]        | [ROLE]                                         |
| :-----: | :--------------- | :--------------------------------------------- |
|  [01]   | Google Benchmark | Runner, timer, JSON export                     |
|  [02]   | `cpptrace`       | Function names of allocation call sites        |
|  [03]   | `glaze`          | JSON of metric classes and counting conditions |
|  [04]   | `xxhash`         | Digests of results, keys of call sites         |
|  [05]   | `magic_enum`     | Names of enumerators                           |

Measurement requirements constrain the alternatives.

| [INDEX] | [PACKAGE]                          | [REASON]                                      |
| :-----: | :--------------------------------- | :-------------------------------------------- |
|  [01]   | `nanobench`                        | Epoch timing cannot take GPU sample durations |
|  [02]   | Catch2 `BENCHMARK`                 | No GPU clock input or native JSON samples     |
|  [03]   | `--benchmark_perf_counters`        | Linux performance events require `libpfm`     |
|  [04]   | `MemoryManager`, `ProfilerManager` | Extra passes inside the timed process         |
|  [05]   | `tools/compare.py`                 | Runs each build in one block                  |
|  [06]   | `heaptrack`, Valgrind              | No arm64 macOS build                          |

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/cpp/<category>/<package>/  # Mirrors libs/cpp/<category>/<package>/
│   ├── CMakeLists.txt                    # Project <library target>-bench and the packages it links
│   ├── main.cpp | main.mm                # register_benchmarks
│   └── <operation>.cpp | .mm             # Cases of one operation family and their fixtures
└── support/cpp/
    ├── bench/                            # rasm-bench: runner, results, metrics, heap recorder, add_benchmark
    ├── metal/                            # rasm-bench-metal: GPU cases, pipeline metrics, add_metal_benchmark
    └── rhino_host/                       # rasm-rhino-bench: Rhino SDK links, add_rhino_benchmark
```

- `tests/CMakeLists.txt` lists each suite under the systems of its library
- `add_benchmark`, `add_metal_benchmark` and `add_rhino_benchmark` compile every source and header of the folder into one executable
- `add_metal_benchmark(<target> LIBRARIES <packages>...)` compiles the kernels of the packages it links into the shader library beside the executable
- Implementations of one operation are variants of one case in one executable. Link both packages
- Builds of the same shaders under different flags take one `add_metal_benchmark` call each with `OPTIONS <flags>...`
- Rename a benchmark project in the commit renaming its package, as the merge base holds no suite of the new name to compare with
- Cases take `<package>/<operation>[/<variant>]` in `snake_case`, and `ArgName` names each parameter (`handles/find/shuffled/count:16384`)
- Functions a `.mm` file alone defines are measured through their declared caller

## [03]-[CASES]

`tests/support/cpp/bench/runner.hpp` and `results.hpp` hold what a case calls:
- `measure` and `measure_batch` take steps to run before each call (a refilled input, `Cache_eviction` for cases named `cold`) and keep them outside time and counts
- `verify` fails a case with a wrong last result, a refused `std::expected` included, and records the digest of the expected one
- Every added counter needs its name and `Metric` passed to `describe`, as decoding refuses an undescribed one
- Counters hold what production code decides. A size or byte count the case itself computes never moves, so it stays out
- `Metric` budget `instructions` or `zero_tolerance` picks its own threshold, any other takes that of its unit and sampling, and sampling `context` leaves it ungated
- Fixtures draw from a `std::mt19937` seeded by their size, as both builds of a comparison share one standard library
- Counts the code promises (calls, passes, refreshes) are Catch2 assertions, and counters measure what a toolchain or machine decides

GPU cases hand `tests/support/cpp/metal/runner.hpp` a `Gpu_workload` of alternating frames with differing digests:
- Runner warms until GPU time of neighboring 8-sample windows agrees, then keeps 2 submissions in flight
- Last frame must match its digest from a submission made alone
- Cases use `UseManualTime()`, with `ArgNames({"width", "height"})` as size
- `ON_DepthImage` shades a pixel from inside the triangle touching it, so depth checks accept the range over each pixel's footprint

Rhino cases reaching documents, render windows, or geometry a running Rhino installs decline outside one, and openNURBS cases run anywhere.

## [04]-[RUNS]

`@rasm/nx-cpp` infers `bench` from executables linking `benchmark::benchmark` in presets of build type `Release` (`release`, `xcode`), each preset a configuration and the first the default:
- `bench` depends on `build` of its preset, and `build` of a benchmark member defaults to that preset
- Base checkouts configure the preset before Nx reads their graph and runs their dependency tasks
- Regressions print the workspace's allocation call sites by function name
- Measured runs refuse Metal debug, validation, capture, and HUD variables, battery power, Low Power Mode, and raised thermal state
- Repetitions on an efficiency core, across a thermal change, or without counters lose their time and keep their counts

Each round starts one process for time and a second under `context.counting_environment` for counts, as counting slows measured code:

| [INDEX] | [PROCESS] | [METRICS]                                                                                                  |
| :-----: | :-------- | :--------------------------------------------------------------------------------------------------------- |
|  [01]   | Plain     | `instructions`, `cycles`, `energy_nj`, `branch_misses`, `cache_misses`, `wall_ns`, `cpu_ns`                |
|  [02]   | Counting  | `alloc_count`, `alloc_bytes`, `live_bytes`, `peak_bytes`, `footprint_bytes`, `lock_contention`, `objc_*`   |
|  [03]   | GPU cases | `gpu_ns`, `encode_ns`, `cpu_wait_ns`, `gpu_stall_ns`, `gpu_allocated_bytes`                                |
|  [04]   | Pipelines | `pipeline_archive_bytes`, `threads_per_threadgroup`, `threadgroup_bytes`, `render_imageblock_sample_bytes` |

- `alloc_count`, `live_bytes`, and `gpu_allocated_bytes` tolerate no growth over the merge base
- `pipeline_archive_bytes` sums standalone Metal archive file sizes for the distinct pipeline descriptors in one workload cycle
- `threads_per_threadgroup` is the smallest group limit among a case's compute pipelines. Metal lowers it as a kernel needs more registers, so a fall fails the case
- `instructions` count the case's thread alone, so work handed to a pool is missing from them
- `instructions` are absent on virtual machines

## [05]-[SUITES]

Each case group names the production change that turns it red:
- `handles/find/*`: `Slot_map::find` adding an indirection or check per lookup, or slots spanning more cache lines (`cpu_ns`)
- `handles/{add,take_add,entries}`: `Slot_map` allocating per insert, leaving freed slots unused, or visiting free slots (`cpu_ns`, `alloc_count`)
- `denoising/*`: denoiser staging a plane copy, adding an OIDN command buffer, or allocating per request (`gpu_ns`, `gpu_passes`)
- `effects/layer/*`: glass panels over a 4K page reading the layer more than once for what passes, shaping pixels no panel covers, or softening a layer no panel blurs (`gpu_ns`, `gpu_peak_bytes`)
- `imaging/*`: kernel doing more work per pixel, spilling registers, or growing its pipeline archive (`gpu_ns`, `threads_per_threadgroup`, `pipeline_archive_bytes`)
- `imaging/{blur,path_blur}/*`: reads that grow with the reach in place of levels and filled gaps (`gpu_ns`), or a full-size picture more between passes (`gpu_peak_bytes`)
- `imaging/motion_blur/*`: the extremes or choices of a tile read at every pixel, or every moment looked at where nothing moves (`gpu_ns`)
- `imaging/{defocus,diffraction}/*`: one wide radius widening the search of every pixel, a level or transform added to the plan (`gpu_ns`), or more scratch pictures held (`gpu_peak_bytes`)
- `materials/bake/*`: stage evaluating more noise, neighbors or fractures per texel (`gpu_ns`), a bake holding more scratch textures (`gpu_peak_bytes`), or a picture moving away from its measured reference (`look_distance`)
- `materials/build/*`: stage or stitched chain compiling into more code (`wall_ns`)
- `reconstruction/view/{enlarged,interpolated}`: view rendered at a third copying a texture MetalFX can use in place, or making its effect again for each frame (`gpu_ns`)
- `scheduling/{sum,compaction,sort,index}`: ordering on the GPU adding a pass or a level, spilling registers, or holding more scratch memory (`gpu_ns`, `gpu_peak_bytes`)
- `vector/*`: tiled coverage binning more segments per tile, adding a pass, or enlarging threadgroup memory (`gpu_ns`, `threadgroup_bytes`)
- `events/deliver_to`: Rhino event delivery copying, retaining, or allocating per selection change (`cpu_ns`, `alloc_count`, `objc_retain`)
- `widgets/display_list_*`: display list edits revalidating, copying, or resolving rows the edit leaves alone (`cpu_ns`)
- `widgets/resolve_candidates`: label declutter comparing candidates beyond its neighborhood, or allocating per resolve (`cpu_ns`, `alloc_count`)
- `widgets/pick`, `widgets/attract/*`: picking or attraction testing parts past their bounds, or a list per query (`cpu_ns`)
- `meshes/{shape,clusters}`: mesh preparation or its curvature tree passing over the triangles once more, or copying rows it could keep (`wall_ns`, `alloc_bytes`)
- `meshes/{sites,curvature,openness,drainage}`: search opening more clusters, measuring more texels than the values need, casting more rays or following water over more strips (`wall_ns`)
- `modeling/{morph_points,morph_mesh}`: a chain of morphs evaluating a point more than once, or copying a cage or a mesh per call (`cpu_ns`, `alloc_bytes`)
- `modeling/{mesh_difference,subd_copies}/workers:*`: cuts or edits of separate pieces waiting for each other (`wall_ns` at 4 workers), or a piece copied more than once per call (`cpu_ns`)
- `render/channel_{read,write}`: channel transfer converting or copying per pixel in place of one span (`cpu_ns`, `alloc_bytes`)
- `viewport/depth_scene_render`: depth scene rendering rebuilding its meshes or buffers per frame (`wall_ns`, `cpu_ns`, `alloc_bytes`)
