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
    ├── metal/                            # rasm-bench-metal: GPU cases, add_metal_benchmark
    └── rhino_host/                       # rasm-rhino-bench: Rhino SDK links, add_rhino_benchmark
```

- `tests/CMakeLists.txt` lists each suite under the systems of its library
- `add_benchmark`, `add_metal_benchmark` and `add_rhino_benchmark` compile every source and header of the folder into one executable
- `add_metal_benchmark(<target> LIBRARIES <packages>...)` compiles the kernels of the packages it links into the shader library beside the executable
- Implementations of one operation are variants of one case in one executable. Link both packages
- Builds of the same shaders under different flags take one `add_metal_benchmark` call each with `OPTIONS <flags>...`
- Rename a benchmark project in the commit renaming its package, as the merge base holds no suite of the new name to compare with
- Cases take `<package>/<operation>[/<variant>]` in `snake_case`, and `ArgName` names each parameter (`widgets/pick/parts:1024`)
- Functions a `.mm` file alone defines are measured through their declared caller

## [03]-[CASES]

`tests/support/cpp/bench/runner.hpp` and `results.hpp` hold what a case calls:
- `measure` and `measure_batch` take steps to run before each call (a refilled input) and keep them outside time and counts
- `verify` fails a case with a wrong last result, a refused `std::expected` included, and records the digest of the expected one
- Every added counter needs its name and `Metric` passed to `describe`, as decoding refuses an undescribed one
- Counters hold what production code decides. A size or byte count the case itself computes never moves, so it stays out
- `Metric` budget `instructions` or `zero_tolerance` picks its own threshold, and any other takes that of its unit and sampling
- `Metric` sampling `context` leaves a counter ungated
- Fixtures draw from a `std::mt19937` seeded by their size, as both builds of a comparison share one standard library
- Counts the code promises (calls, passes, refreshes) are Catch2 assertions, and counters measure what a toolchain or machine decides

Cases of an operation `rasm-graphics` plans hand `register_plan` of `tests/support/cpp/metal/runner.hpp` a `Work`:
- `Work` holds the planner and its record, content for each role, the role it wants, and a predicate or the exact numbers of the result
- `run_plan` runs that plan through `graphics_session`, as a host does, in place of kernels ordered by the case
- `measure_gpu` waits until GPU time of neighboring windows of 8 calls agrees, then takes each call's own GPU time
- Cases that run no plan (MetalFX, drawings of `vector`, bakes) hand `measure_gpu` a call returning its GPU seconds
- Sizes are `width` and `height` of the picture a host shows, and other arguments are values a decision chooses between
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

| [INDEX] | [PROCESS] | [METRICS]                                                                   |
| :-----: | :-------- | :-------------------------------------------------------------------------- |
|  [01]   | Plain     | `wall_ns`, `cpu_ns`, and on macOS `instructions`, `cycles`, `energy_nj`     |
|  [02]   | Counting  | `alloc_count`, `alloc_bytes`, `live_bytes`, `peak_bytes`, `footprint_bytes` |
|  [03]   | GPU cases | `gpu_ns`, `wall_ns`, `gpu_peak_bytes`                                       |

- `alloc_count` and `live_bytes` tolerate no growth over the merge base
- `gpu_peak_bytes` is the most the session held at once for textures and buffers of its own
- `instructions` count the case's thread alone, so work handed to a pool is missing from them

## [05]-[SUITES]

Cases stay where somebody decides by their number, and each group names the production change that turns it red:
- `denoising/{view,still}`: moving view or finished 8K picture waiting for a copied plane, or a filter made again per request (`wall_ns`)
- `effects/layer/*`: 16 panels over a 4K page, held to a 120 Hz frame, reading the layer twice or shaping pixels none covers (`gpu_ns`)
- `imaging/{blur,path_blur}/*`: reads that grow with the reach past their budget of 256 (`gpu_ns`), or one more full-size picture (`gpu_peak_bytes`)
- `imaging/defocus/*`: one wide radius widening the search of every pixel, at each `highlight_detail` the default is chosen from (`gpu_ns`)
- `imaging/motion_blur/*`: extremes of a tile read at every pixel, or every moment read where nothing moves (`gpu_ns`)
- `imaging/{camera,diffraction}/*`: effect of a 4K view adding a level or a transform (`gpu_ns`), or a scratch picture (`gpu_peak_bytes`)
- `imaging/local_tone`: grade by area holding a full-size picture between passes at 8K (`gpu_peak_bytes`)
- `imaging/analysis/*`: scope, outlines or motion beside a running grade reading a pixel twice, or finding motion at full size (`gpu_ns`)
- `imaging/print/crumpled_sheet`: pixels measuring folds far from them, which decides whether folds need a grid (`gpu_ns`)
- `imaging/warping/strokes`: pixels reading strokes that miss their group, which decides how strokes are grouped (`gpu_ns`)
- `imaging/warping/sort`: 16K scan sorting with one more pass (`gpu_ns`), or in more scratch than the machine holds (`gpu_peak_bytes`)
- `imaging/{masks,color}/*`: each node of a selection, or each of 40 titles, taking a pass of its own (`gpu_ns`)
- `materials/bake/*`: stage evaluating more noise, neighbors or fractures per texel (`gpu_ns`), or holding more textures (`gpu_peak_bytes`)
- `materials/chain/*`: steps passing maps through textures in place of one joined kernel (`gpu_ns`, `gpu_peak_bytes`)
- `materials/build/*`: first picture of a material waiting for a stage that compiles into more code (`wall_ns`)
- `reconstruction/view/*`: view traced at a third copying a texture MetalFX reads in place, or making its effect again per frame (`gpu_ns`)
- `scheduling/*`: ordering on the GPU adding a pass or a level (`gpu_ns`), or holding more scratch memory (`gpu_peak_bytes`)
- `vector/scattered/*`: drawing of 100,000 shapes binning more segments per tile, or counting again when nothing changed (`gpu_ns`)
- `vector/scattered/picked`: click testing every shape of a page, which decides whether hits need an index (`gpu_ns`)
- `vector/moved`: preparation walking all shapes for one that moves, which decides whether unmoved ones keep their rows (`cpu_ns`)
- `vector/{page_tile,folded}`: shapes outside the tile kept, or each instance flattened again (`gpu_ns`)
- `events/deliver_to`: Rhino event delivery copying or allocating per selection change (`cpu_ns`, `alloc_count`)
- `widgets/display_list_*`: display list edits revalidating, copying, or resolving rows the edit leaves alone (`cpu_ns`)
- `widgets/resolve_candidates`: label declutter comparing candidates beyond its neighborhood, or allocating per resolve (`cpu_ns`, `alloc_count`)
- `widgets/{pick,attract}`: hovering or dragging testing parts past their bounds, or making a list per query (`cpu_ns`)
- `meshes/{shape,clusters}`: preparation of a mesh passing over its triangles once more, or copying rows it could keep (`wall_ns`, `alloc_bytes`)
- `meshes/{sites,curvature,openness,drainage}`: search opening more clusters, casting more rays or following water over more strips (`wall_ns`)
- `modeling/{morph_points,morph_mesh}`: chain of morphs evaluating a point twice, or copying a cage or a mesh per call (`cpu_ns`, `alloc_bytes`)
- `modeling/{mesh_difference,subd_copies}/workers:*`: pieces waiting for each other (`wall_ns` at 4 workers), or copied twice (`cpu_ns`)
- `render/channel_{read,write}`: channel transfer converting or copying per pixel in place of one span (`cpu_ns`, `alloc_bytes`)
- `viewport/depth_scene_render`: depth scene rebuilding its meshes or buffers per frame (`wall_ns`, `cpu_ns`, `alloc_bytes`)
