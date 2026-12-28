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
│   ├── libraries/<category>/  # rasm-bench-<category>, library interpreter
│   └── blender/               # Blender uv root and interpreter
│       ├── libraries/<package>/  # rasm-bench-blender-libraries, headless
│       ├── extension/         # rasm-bench-extension, inside Blender
│       └── <product>/         # rasm-bench-<product>, inside Blender
└── support/python/
    ├── testing/bench.py       # rasm.testing.bench
    └── blender_host/bench/    # rasm.blender_host.bench: scenes, devices, Cycles log
```

- Projects are uv members without `[build-system]`, and Blender projects take a `suites` row in `.config/nx.json`
- Folders nest one level below a domain folder, as test tasks ignore no deeper benchmark path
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
- `rasm-blender-pytest` installs the packed extension and runs pytest inside Blender with `--python-use-system-env`, so the hash seed holds
- Blender sessions add a `__session__` entry with resident, undo, and footprint memory, and refuse a round under 98% of its time on performance cores
- Cases rendering through Cycles under `gpu` add `render_ns`, `render_sample_ns`, and `render_peak_bytes` of each measured render

## [05]-[BREAKS]

Each row names the production change that turns its cases red and the metric that change moves:
- `bench_records_faults` `test_accumulated`, `test_accumulated_faults`, `test_completed`: an effect builder or one more pass per result, and work added per call in the case of 25,000 short reads (`wall_ns`)
- `bench_records_files` `test_record_file_write`: `RecordFile.write` syncing or writing the file twice at 100 records (`wall_ns`, `written_bytes`), or encoding it twice at 10,000 (`wall_ns`)
- `bench_records_files` `test_record_file_read`: `RecordFile.read` decoding to builtins in place of its typed decoder (`wall_ns`, `alloc_count`)
- `bench_records_hashes` `test_content_hash`: `content_hash` re-encoding each mapping to order its keys at 10,000 records, or building a codec on each call at one (`wall_ns`)
- `bench_records_hashes` `test_content_hash_arrays`: `content_hash` widening a whole plane in place of chunks (`peak_bytes`, `wall_ns`)
- `bench_records_hashes` `test_file_hash`: `file_hash` reading the whole file before hashing it (`peak_bytes`)
- `bench_records_trees` `test_tree_diff`, `test_tree_patched`: `diff` or `patched` finding nodes by scanning rows in place of the keyed index, or `diff` matching siblings by more than one sorted pass (`wall_ns`)
- `bench_records_trees` `test_tree_updates_from`, `test_tree_reversals`: `updates_from` or `reversals` rebuilding nodes the trees do not share (`wall_ns`, `peak_bytes`)
- `bench_records_traversal` `test_reachable`: `reachable` testing visits against a sequence in place of a set, quadratic on the lattice (`wall_ns`)
- `bench_typography_builds`: `constructed` importing the original or compiling features more than once per build (`wall_ns`, `peak_bytes`)
- `bench_typography_measure`: `gap` measuring disjoint pairs past their box separation, or a restroke fit restarting per mark (`wall_ns`)
- `bench_typography_paths`: `union`, `groups`, or `offset` running a boolean per glyph pair (`wall_ns`, `instructions`)
- `bench_typography_plans`: plan rule or `Metrics.measured` reshaping a line in place of reading the cache (`wall_ns`, `instructions`)
- `bench_typography_requirements`: requirement measuring outlines or pieces per glyph pair in place of once per glyph (`wall_ns`)
- `bench_typography_runs`: warm `Binary` building its HarfBuzz font, shape plan, or outline cache again (`wall_ns`, `alloc_count`)
- `bench_cli_application` `test_version`: `--version` loading telemetry, results, or arrays at start, which also fails the case (`wall_ns`, `resident_peak_bytes`)
- `bench_cli_application` `test_results`: a command loading more before its first line at 4 results, or spending more on each line at 65,536 (`wall_ns`)
- `bench_telemetry_logs` `test_logger_disabled`: disabled entry merging context or formatting before its level check (`wall_ns`)
- `bench_telemetry_logs` `test_handler_formatted`, `test_relay_output`: per-key redaction walks, or relay decoding before splitting (`wall_ns`)

### [05.1]-[BLENDER]

The library suite measures operations that can run outside Blender. Each package owns its cases under `libraries/`. Fixture setup, reference calculations and output inspection stay outside the timed operation.

| [INDEX] | [MODULE]                    | [REGRESSION THE CASE EXPOSES]                                                                        |
| :-----: | :-------------------------- | :--------------------------------------------------------------------------------------------------- |
|  [01]   | `bench_lighting_solar`      | Annual sun paths compute individual samples repeatedly or mishandle leap years                       |
|  [02]   | `bench_rasters_apertures`   | A clipped pixel forces the entire diffraction pupil to refine its area estimate                      |
|  [03]   | `bench_rasters_calibration` | Sampling a perspective color chart scans the full plate for every patch                              |
|  [04]   | `bench_rasters_comparison`  | A review applies the display transform again for each difference metric                              |
|  [05]   | `bench_rasters_documents`   | Layered TIFF and linear DNG delivery make redundant copies during encoding                           |
|  [06]   | `bench_rasters_film`        | Film transforms evaluate each lattice point separately                                               |
|  [07]   | `bench_rasters_images`      | ZIP EXR delivery or a warm read converts the frame more than once                                    |
|  [08]   | `bench_rasters_luts`        | Splitting a grade into a transform and a cube processes each sample separately                       |
|  [09]   | `bench_rasters_metering`    | Exposure and before-and-after histograms rescan a plate for individual channels or bins              |
|  [10]   | `bench_rasters_multilayer`  | Reading selected passes decodes unused parts, or a fingerprint processes individual pixels in Python |
|  [11]   | `bench_rasters_panoramas`   | A perspective view constructs a new rotation at each sample                                          |
|  [12]   | `bench_rasters_temporal`    | Reconstructing a frame copies both neighbors before motion compensation                              |
|  [13]   | `bench_render_jobs_queue`   | Polling a live queue revisits each job for every frame in its forecast                               |

The installed suites use Blender data and the host graphics context. The viewport cases time draw submission. Framebuffer readback runs after the draw.

| [INDEX] | [MODULE]                  | [OPERATION]                                                                          |
| :-----: | :------------------------ | :----------------------------------------------------------------------------------- |
|  [01]   | `bench_extension_images`  | Read a 4K floating-point image into a fresh array                                    |
|  [02]   | `bench_extension_routing` | Split one view layer into separate EXR files while retaining the other layers’ nodes |
|  [03]   | `bench_extension_canvas`  | Redraw a vectorscope in a live viewport                                              |
|  [04]   | `bench_darkroom_stacks`   | Remove a middle grade from a populated compositor stack                              |
|  [05]   | `bench_darkroom_previews` | Reopen a look browser with a partially populated preview cache                       |
|  [06]   | `bench_darkroom_loupe`    | Move the image loupe between two regions of the plate                                |
