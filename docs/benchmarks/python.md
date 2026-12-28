# [PYTHON_BENCHMARKS]

`pytest-benchmark` suites under `tests/benchmarks/python/` measure Python libraries and code Blender's interpreter loads. Use `docs/benchmarks/gate.md` for the comparison and metric names.

## [01]-[PACKAGES]

Suites declare `rasm-testing[bench]` in their uv root's `bench` group, which brings `pytest-benchmark` and `pytest-memray`. Rejected packages:

| [INDEX] | [PACKAGE]         | [REASON]                                                                |
| :-----: | :---------------- | :---------------------------------------------------------------------- |
|  [01]   | `pyperf`          | Workers start `sys.executable`, an interpreter without `bpy` in Blender |
|  [02]   | `asv`             | Builds environments outside uv, with no pytest fixtures                 |
|  [03]   | `pytest-codspeed` | Blocks `pytest-benchmark`, and needs its vendor's runner                |

`pytest-memray --fail-on-increase` stays off, as it keeps a stored baseline.

## [02]-[LAYOUT]

```text
tests/
├── benchmarks/python/
│   ├── <category>/<package>/  # rasm-bench-<package>, library interpreter
│   └── blender/               # Blender uv root and interpreter
│       ├── <category>/<package>/  # rasm-bench-<package>, headless
│       ├── extension/         # rasm-bench-extension, inside Blender
│       └── <product>/         # rasm-bench-<product>, inside Blender
└── support/python/
    ├── testing/bench.py       # rasm.testing.bench
    └── blender_host/          # rasm.blender_host: benchmarks.py, scenes.py, cycles_log.py
```

- Projects are uv members without `[build-system]`, and projects running inside Blender take a `suites` row in `.config/nx.json`
- Files take `bench_<library>_<module>.py`, and functions `test_<subject>_<operation>`
- Parameter ids take `<axis>=<value>` (`owners=10000`), and both builds of a comparison match cases by pytest node id

## [03]-[CASES]

Passes of `rasm.testing.bench` run outside timed rounds, and cases merge their results into `benchmark.extra_info`, where finite numbers become counts:

| [INDEX] | [PASS]      | [METRICS]                                              | [HOSTS]     |
| :-----: | :---------- | :----------------------------------------------------- | :---------- |
|  [01]   | `counted`   | `instructions`                                         | Darwin      |
|  [02]   | `traced`    | `peak_bytes`                                           | All         |
|  [03]   | `allocated` | `alloc_count`                                          | Not Windows |
|  [04]   | `written`   | `written_bytes`                                        | Not Windows |
|  [05]   | `waited`    | `resident_peak_bytes` of a child process               | Not Windows |

- Give a round enough calls to take 20 µs or more. The gate ignores 500 ns of the time one call takes, more than a quarter of a filtered log entry
- Report a metric a named change moves, as each one more raises the pairs of rounds a run needs
- `digest` in `extra_info` takes `digest_bytes` of the checked result
- `traced` counts Python objects and NumPy arrays. It misses other native buffers, which the subject's `test` suite bounds
- `waited` starts the program through a small one, as Linux counts the memory of the process starting a program into its peak
- Memory budgets (`limit_memory`, `limit_leaks`, `limit_leaked_objects`) sit in the subject's cached `test` suite
- `rasm.testing.bench` loads `pytest-memray` off Windows. A suite's `limit_leaks` takes a `filter_fn` leaving out what the profiler allocates itself

## [04]-[RUNS]

`@rasm/nx-python` infers `bench` for members holding `bench_*.py`, and `@rasm/nx-blender` for `suites` rows. Merge-base checkouts install their own uv environments, and Blender checkouts pack their own archive:

| [INDEX] | [CONFIGURATION] | [RUNS]                                                | [PROJECTS]           |
| :-----: | :-------------- | :---------------------------------------------------- | :------------------- |
|  [01]   | `gpu`           | Blender on the GPU backend of its OS, with Cycles log | Blender              |
|  [02]   | `viewport`      | Windowed Blender                                      | Rows with `ui: true` |

- Executor pins `PYTHONHASHSEED`, and `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, and `VECLIB_MAXIMUM_THREADS` at 1
- Reports go to `<benchmarkPath>/<member>.bench.json`, or to the mode's folder under the Blender suite's artifact folder
- `blender-pytest` installs the packed extension and runs pytest inside Blender with `--python-use-system-env`, so the hash seed holds
- Blender sessions add a `__session__` entry with resident, undo, and footprint memory, and refuse a round under 98% of its time on performance cores
- Cases rendering through Cycles under `gpu` add `render_ns`, `render_sample_ns`, and `render_peak_bytes` of each measured render

## [05]-[BREAKS]

Each row names the production change that turns its cases red and the metric that change moves:
- `bench_records_hashes`: `content_hash` widening a whole image in place of chunks, or converting its samples twice (`peak_bytes`, `wall_ns`)
- `bench_fonts_builds`: `built` importing the original, shaping a line or compiling features more than once per build (`wall_ns`, `peak_bytes`)
- `bench_fonts_checks`: check measuring outlines or pieces per glyph pair in place of once per glyph (`wall_ns`)
- `bench_cli_application`: `--version` loading telemetry, results or arrays at start, or a command loading more before its first line (`wall_ns`, `resident_peak_bytes`)

### [05.1]-[BLENDER]

Suites of single packages measure operations that can run outside Blender. Fixture setup, reference calculations and output inspection stay outside the timed operation.

| [INDEX] | [MODULE]                   | [REGRESSION THE CASE EXPOSES]                                                   |
| :-----: | :------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | `bench_rasters_apertures`  | A clipped pixel forces the entire diffraction pupil to refine its area estimate |
|  [02]   | `bench_rasters_comparison` | A review applies the display transform again for each difference metric         |
|  [03]   | `bench_rasters_film`       | Film transforms evaluate each lattice point separately                          |
|  [04]   | `bench_rasters_metering`   | Before-and-after histograms rescan a plate for individual channels or bins      |
|  [05]   | `bench_rasters_temporal`   | Reconstructing a frame copies both neighbors before motion compensation         |
|  [06]   | `bench_render_jobs_queue`  | Polling a live queue revisits each job for every frame in its forecast          |

The installed suites use Blender data and the host graphics context. The viewport cases time draw submission. Framebuffer readback runs after the draw.

| [INDEX] | [MODULE]                  | [OPERATION]                                                                          |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------- |
|  [01]   | `bench_extension_panels`  | Redraw a sidebar of thirty panels and a sorted list over ten thousand objects        |
|  [02]   | `bench_extension_routing` | Split one view layer into separate EXR files while retaining the other layers’ nodes |
|  [03]   | `bench_darkroom_stacks`   | Remove a middle grade from a populated compositor stack                              |
|  [04]   | `bench_darkroom_loupe`    | Move the image loupe between two regions of the plate                                |
