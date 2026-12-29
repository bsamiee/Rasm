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
    ├── metal/                            # rasm-bench-metal: GPU cases, pass times, pipeline limits, add_metal_benchmark
    └── rhino_host/                       # rasm-rhino-bench: Rhino SDK links, add_rhino_benchmark
```

- `rasm-bench` builds on macOS, Linux and Windows, and `tests/CMakeLists.txt` lists each suite under the systems of its library
- `add_benchmark`, `add_metal_benchmark` and `add_rhino_benchmark` compile every source and header of the folder into one executable
- `add_metal_benchmark(<target> LIBRARIES <packages>...)` compiles the kernels of the packages it links into the shader library beside the executable
- Implementations of one operation are variants of one case in one executable. Link both packages
- Builds of the same shaders under different flags take one `add_metal_benchmark` call each with `OPTIONS <flags>...`
- Rename a benchmark project in the commit renaming its package, as the merge base holds no suite of the new name to compare with
- Cases take `<package>/<operation>[/<variant>]` in `snake_case`, and `ArgName` names each parameter (`widgets/pick/parts:1024`)
- Functions a `.mm` file alone defines are measured through their declared caller

## [03]-[CASES]

`tests/support/cpp/bench/runner.hxx` and `results.hxx` hold what a case calls:
- `measure` and `measure_batch` take steps to run before each call (a refilled input, `Cache_eviction` for a case named `cold`) and keep them outside time and counts
- Cases registered with `Threads(<n>)` publish thread counters as means over their threads, and process counts from the first
- `verify` fails a case with a wrong last result, a refused `std::expected` included, and records the digest of the expected one
- Every added counter needs its name and `Metric` passed to `describe`, as decoding refuses an undescribed one
- Counters hold what production code decides. A size or byte count the case itself computes never moves, so it stays out
- `Metric` budget `instructions` or `zero_tolerance` picks its own threshold, and any other takes that of its unit and sampling
- `Metric` sampling `context` leaves a counter ungated
- Fixtures draw from a `std::mt19937` seeded by their size, as both builds of a comparison share one standard library
- Counts the code promises (calls, passes, refreshes) are Catch2 assertions, and counters measure what a toolchain or machine decides

Cases of an operation `rasm-graphics` plans hand `register_plan` of `tests/support/cpp/metal/runner.hxx` a `Work`:
- `Work` holds the planner and its record, content for each role, the role it wants, and a predicate or the exact numbers of the result
- `size` states an input or a result that is no picture of the case's extent, as a palette or a table
- `renewed` makes prepared resources anew at each call, and `followed` runs the calls as frames of one stream
- `run_plan` runs that plan through `graphics_session`, as a host does, in place of kernels ordered by the case
- Calls repeat the operation until they span 1,000 ticks of the GPU's timestamp, so a small layer reads above the clock's step
- `measure_gpu` waits until GPU time of neighboring windows of 8 calls agrees, then takes each call's own GPU time
- After the timed calls the plan runs through the scheduler's own queue, step by step, for the times of its passes and the limits of its pipelines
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

| [INDEX] | [PROCESS] | [METRICS]                                                                                                                      |
| :-----: | :-------- | :----------------------------------------------------------------------------------------------------------------------------- |
|  [01]   | Plain     | `wall_ns`, `cpu_ns`, `instructions`, `cycles`, `energy_nj`, `branch_misses`, `cache_misses`                                    |
|  [02]   | Counting  | `alloc_count`, `alloc_bytes`, `live_bytes`, `peak_bytes`, `footprint_bytes`, `lock_contention`, `objc_*`                       |
|  [03]   | GPU cases | `gpu_ns`, `wall_ns`, `cpu_ns`, `gpu_peak_bytes`, `gpu_allocated_bytes`                                                         |
|  [04]   | Plans     | `pass_<kernel>_ns`, `threads_per_threadgroup`, `threadgroup_bytes`, `render_imageblock_sample_bytes`, `pipeline_archive_bytes` |

Systems count what they offer, and a counter a system or host lacks leaves its row out:

| [INDEX] | [SYSTEM] | [COUNTERS]                                                                                  | [NEEDS]                                                                                                  |
| :-----: | :------- | :------------------------------------------------------------------------------------------ | :------------------------------------------------------------------------------------------------------- |
|  [01]   | macOS    | Instructions, cycles, energy, share on performance cores, locks, messages of Objective-C    | None                                                                                                     |
|  [02]   | Linux    | Instructions, cycles, branch and cache misses, energy of the processor package, locks       | `perf_event_paranoid` of 2 or less, readable `energy_uj` files, no virtual machine for hardware counters |
|  [03]   | Windows  | Cycles, allocations through `operator new`, committed memory in place of an interval's peak | None                                                                                                     |

- `alloc_count`, `live_bytes` and `gpu_allocated_bytes` tolerate no growth over the merge base
- `gpu_peak_bytes` is the most the session held at once for textures and buffers of its own, and `gpu_allocated_bytes` what the device holds more after the timed calls
- `threads_per_threadgroup` is the smallest limit among a plan's kernels. Metal lowers it as a kernel takes more registers, so a fall fails the case
- `pipeline_archive_bytes` is the size of the archive a session keeps of the plan's pipelines
- `pass_<kernel>_ns` is reported alone, as it names the pass behind a slower `gpu_ns`
- `cpu_ns` of a GPU case is what planning and encoding cost the caller, and `wall_ns` past `gpu_ns` is waiting
- `lock_contention` counts acquisitions of a mutex or an unfair lock another thread held
- `instructions` count the case's thread alone, so work handed to a pool is missing from them

## [05]-[SUITES]

Each group names the production change that turns it red:
- `denoising/{view,still}/copied:0`: moving view or finished 8K picture over buffers staging a copy (`wall_ns`, `gpu_allocated_bytes`), or a filter made again per request (`wall_ns`)
- `denoising/{view,still}/copied:1`: textures of another kind copied more than once each way (`wall_ns`)
- `effects/layer/*`: 16 panels over a 4K page, held to a 120 Hz frame, reading the layer twice or shaping pixels none covers (`gpu_ns`)
- `imaging/{blur,path_blur}/*`: reads that grow with the reach past their budget of 256 (`gpu_ns`), or one more full-size picture (`gpu_peak_bytes`)
- `imaging/{blur,path_blur}/*/width:176`: blur of a button planning a level or a pass its size has no use for (`wall_ns`, `gpu_ns`)
- `imaging/blur/disc`: flat disc run as crossed lines, or read whole at full size (`gpu_ns`)
- `imaging/path_blur/{parted,turning}`: wavelengths each taking a walk of their own, or motion read again at every step (`gpu_ns`)
- `imaging/correlation/{whole,in_lines}`: taps read twice, or a filter whose rows are multiples no longer run as two lines (`gpu_ns` at side 15)
- `imaging/contours`: each mark or stroke searching in a pass of its own (`gpu_ns`)
- `imaging/defocus/*`: one wide radius widening the search of every pixel, at each `highlight_detail` the default is chosen from (`gpu_ns`)
- `imaging/defocus/hand_over_ground`: radius worked out from depth again at every read (`gpu_ns`)
- `imaging/motion_blur/*`: extremes of a tile read at every pixel, or every moment read where nothing moves (`gpu_ns`)
- `imaging/{camera,diffraction}/*`: effect of a 4K view adding a level or a transform (`gpu_ns`), or a scratch picture (`gpu_peak_bytes`)
- `imaging/camera/{ghosts,shafts}`: each of 32 images drawn over the whole frame at full size, or shafts sampled past their count (`gpu_ns`)
- `imaging/camera/sensor/filter:*`: sensor in three layers paying for a demosaic, or Bayer for the wider search of six by six (`gpu_ns`)
- `imaging/local_tone`: grade by area holding a full-size picture between passes at 8K (`gpu_peak_bytes`)
- `imaging/analysis/*`: scope, outlines or motion beside a running grade reading a pixel twice, or finding motion at full size (`gpu_ns`)
- `imaging/analysis/{histogram,waveform}/ramped:0`: all pixels adding to one bin without gathering in their group first (`gpu_ns`)
- `imaging/analysis/{readings,palette,tile_tones}`: a pass for each measure, each color or each tile (`gpu_ns`)
- `imaging/film/{clean,worn,crowded,moldy}`: pixels testing marks far from them, or grain, gate and leak each taking a pass (`gpu_ns`)
- `imaging/film/burn/seconds:*`: burn worked out from its start for every frame at full size (`gpu_ns`, `gpu_peak_bytes`)
- `imaging/video/tape/copies:*`: copy of a tape taking more passes than the one before it (`gpu_ns` at 4 copies)
- `imaging/video/{jpeg,codec,glitch}`: block coded, moved or placed again by each of its pixels (`gpu_ns`)
- `imaging/painting/{mosaic,tesserae,glyphs}`: piece looked for past its neighbors, or the choice among 6,000 characters made at each pixel of a cell (`gpu_ns`)
- `imaging/painting/brush/*`: sectors of a brush read apart, or reads that grow with the square of its radius (`gpu_ns`)
- `imaging/painting/dither/*`: nearest color looked for among a whole palette more than once for a pixel (`gpu_ns` at 64 colors)
- `imaging/patterns/density/*`: noise evaluating neighbors twice, or an octave past its detail (`gpu_ns`, `threads_per_threadgroup`)
- `imaging/print/crumpled_sheet`: pixels measuring folds far from them, which decides whether folds need a grid (`gpu_ns`)
- `imaging/print/separation/plates:*`: inks of a new job solved from nothing at each size of the table in place of the coarser one (`gpu_ns`)
- `imaging/warping/strokes`: pixels reading strokes that miss their group, which decides how strokes are grouped (`gpu_ns`)
- `imaging/warping/sort`: 16K scan sorting with one more pass (`gpu_ns`), or in more scratch than the machine holds (`gpu_peak_bytes`)
- `imaging/{masks,color}/*`: each node of a selection, each of 40 titles or each of 8 pictures taking a pass of its own (`gpu_ns`)
- `materials/bake/*`: stage evaluating more noise, neighbors or fractures per texel (`gpu_ns`), or holding more textures (`gpu_peak_bytes`)
- `materials/chain/*`: steps passing maps through textures in place of one joined kernel (`gpu_ns`, `gpu_peak_bytes`)
- `materials/build/*`: first picture of a material waiting for a stage that compiles into more code (`wall_ns`)
- `reconstruction/view/*`: view traced at a third copying a texture MetalFX reads in place, or making its effect again per frame (`gpu_ns`)
- `scheduling/*`: ordering on the GPU adding a pass or a level (`gpu_ns`), or holding more scratch memory (`gpu_peak_bytes`)
- `scheduling/sort/half_key`: sort passing over digits its caller left out (`gpu_ns`)
- `vector/scattered/*`: drawing of 100,000 shapes binning more segments per tile, or counting again when nothing changed (`gpu_ns`)
- `vector/{page_tile,folded}`: shapes outside the tile kept, or each instance flattened again (`gpu_ns`)
- `events/deliver_to`: Rhino event delivery copying, retaining or allocating per selection change (`cpu_ns`, `alloc_count`, `objc_retain`)
- `handles/find/{warm,cold}`: lookup of a handle adding an indirection, or slots spread over more cache lines (`cpu_ns`, `cache_misses`)
- `handles/{add,take_add,entries}`: slot map allocating per insert, leaving freed slots unused, or walking past free ones slowly (`cpu_ns`, `alloc_count`)
- `widgets/display_list_*`: display list edits revalidating, copying, or resolving rows the edit leaves alone (`cpu_ns`)
- `widgets/display_list_values_set/shared`: program that 64 parts share evaluated for each of them (`cpu_ns`)
- `widgets/resolve_candidates`: label declutter comparing candidates beyond its neighborhood, or allocating per resolve (`cpu_ns`, `alloc_count`)
- `widgets/{pick,attract}`: hovering or dragging testing parts past their bounds, or making a list per query (`cpu_ns`)
- `meshes/{shape,clusters}`: preparation of a mesh passing over its triangles once more, or copying rows it could keep (`wall_ns`, `alloc_bytes`)
- `meshes/{shape,clusters}/triangles:512`: bolt of a building paying for threads and tables of a wall (`wall_ns`, `alloc_count`)
- `meshes/{sites,curvature,openness,drainage}`: search opening more clusters, casting more rays or following water over more strips (`wall_ns`)
- `modeling/{morph_points,morph_mesh}`: chain of morphs evaluating a point twice, or copying a cage or a mesh per call (`cpu_ns`, `alloc_bytes`)
- `modeling/{mesh_difference,subd_copies}/workers:*`: pieces waiting for each other (`wall_ns` at 4 workers, `lock_contention`), or copied twice (`cpu_ns`)
- `render/channel_{read,write}`: channel transfer converting or copying per pixel in place of one span (`cpu_ns`, `alloc_bytes`)
- `viewport/depth_scene_render`: depth scene rebuilding its meshes or buffers per frame (`wall_ns`, `cpu_ns`, `alloc_bytes`)

Swift cases in `tests/benchmarks/swift/Benchmarks/MetalBenchmarks/` time color steps and warps, which Swift alone composes, and lightning.
