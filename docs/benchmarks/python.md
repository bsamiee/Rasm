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
tests/benchmarks/python/
├── libraries/<category>/     # rasm-bench-<category>, library interpreter
└── blender/                  # Blender uv root and interpreter
    ├── libraries/            # rasm-bench-blender-libraries, headless
    ├── extension/            # rasm-bench-extension, inside Blender
    └── <product>/            # rasm-bench-<product>, inside Blender
tests/support/python/testing/bench.py      # rasm.testing.bench
tests/support/python/blender_host/bench/   # rasm.blender_host.bench: scenes, devices, Cycles log
```

- Projects are uv members without `[build-system]`, and Blender projects take a `suites` row in `nx.json`
- Folders nest one level below a domain folder, as test tasks ignore no deeper benchmark path
- Files take `bench_<library>_<module>.py`, and functions `test_<subject>_<operation>`
- Parameter ids take `<axis>=<value>` (`owners=10000`), and both builds of a comparison match cases by pytest node id

## [03]-[CASES]

Passes of `rasm.testing.bench` run outside timed rounds, and cases merge their results into `benchmark.extra_info`, where finite numbers become counts:

| [INDEX] | [PASS]      | [METRICS]                                              | [HOSTS]     |
| :-----: | :---------- | :----------------------------------------------------- | :---------- |
|  [01]   | `counted`   | `instructions`, `cycles`                               | Darwin      |
|  [02]   | `traced`    | `peak_bytes`, `gen0_collections` to `gen2_collections` | All         |
|  [03]   | `allocated` | `alloc_count`                                          | Not Windows |
|  [04]   | `written`   | `written_bytes`                                        | Not Windows |
|  [05]   | `waited`    | `resident_peak_bytes` of a child process               | Not Windows |

- `digest` in `extra_info` takes `digest_bytes` of the checked result
- `leaked_objects`, `live_bytes`, and `retain_release_delta` tolerate no growth
- `traced` misses native buffers, which the subject's `test` suite bounds
- Memory budgets (`limit_memory`, `limit_leaks`, `memory_footprint_budget`) sit in the subject's cached `test` suite
- `rasm.testing.bench` loads `pytest-memray` off Windows, and `fixture_cache_filter` names each bounded cache a leak budget ignores

## [04]-[RUNS]

`@rasm/nx-python` infers `bench` for members holding `bench_*.py`, and `@rasm/nx-blender` for `suites` rows. Merge-base checkouts install their own uv environments, and Blender checkouts pack their own archive:

| [INDEX] | [CONFIGURATION] | [RUNS]                                                | [PROJECTS]           |
| :-----: | :-------------- | :---------------------------------------------------- | :------------------- |
|  [01]   | `smoke`         | Each case once with its checks, compared with nothing | All                  |
|  [02]   | `gpu`           | Blender on the GPU backend of its OS, with Cycles log | Blender              |
|  [03]   | `viewport`      | Windowed Blender                                      | Rows with `ui: true` |

- Executor pins `PYTHONHASHSEED`, and `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, and `VECLIB_MAXIMUM_THREADS` at 1
- Reports replace `<benchmarkPath>/<member>.suite.json`, or `suite.json` under the Blender suite's artifact folder
- `rasm-blender-pytest` installs the packed extension and runs pytest inside Blender with `--python-use-system-env`, so the hash seed holds
- Blender sessions add a `__session__` entry with resident, undo, and footprint memory, and refuse a round under 98% of its time on performance cores
- Cases rendering through Cycles under `gpu` add `render_ns`, `render_sample_ns`, and `render_peak_bytes` of each measured render

## [05]-[BREAKS]

Each row names the production change that turns its cases red and the metric that change moves:

- `bench_records_stores` `test_record_file_written`: `RecordFile.written` encoding the record twice, or syncing more than the staged file and its folder (`wall_ns`, `written_bytes`)
- `bench_records_stores` `test_record_file_read`: `RecordFile.read` decoding to builtins before converting in place of its typed decoder (`wall_ns`, `alloc_count`)
- `bench_records_stores` `test_content_hash`: `content_hash` re-encoding each mapping to order its keys (`wall_ns`, `instructions`)
- `bench_records_stores` `test_content_hash_arrays`: `content_hash` widening a whole plane to `float64` at once in place of chunk by chunk (`peak_bytes`, `wall_ns`)
- `bench_records_trees` `test_tree_diff`, `test_tree_merge`: `diff` or `merge` finding owners by scanning rows in place of the keyed index (`wall_ns`)
- `bench_records_trees` `test_tree_transfer`, `test_tree_revert`: `transfer` or `revert` rebuilding owners the trees do not share (`wall_ns`, `peak_bytes`)
- `bench_records_trees` `test_reached`: `reached` testing visits against a sequence in place of a set, quadratic on the lattice (`wall_ns`)
- `bench_typography_builds`: `constructed` importing the original or compiling features more than once per build (`wall_ns`, `peak_bytes`)
- `bench_typography_measure`: `gap` measuring disjoint pairs past their box separation, or a restroke fit restarting per mark (`wall_ns`)
- `bench_typography_paths`: `union`, `groups`, or `offset` running one boolean per glyph pair in place of one per span or glyph (`wall_ns`, `instructions`)
- `bench_typography_plans`: plan rule or `Metrics.measured` shaping a corpus line again in place of reading the shaped cache (`wall_ns`, `instructions`)
- `bench_typography_requirements`: requirement measuring outlines or pieces per glyph pair in place of once per glyph (`wall_ns`)
- `bench_typography_runs`: warm `Binary` building its HarfBuzz font, shape plan, or outline cache again (`wall_ns`, `alloc_count`)
- `bench_cli_invocations` `test_invoked`: dispatch opening telemetry or reading settings again inside a held scope (`wall_ns`)
- `bench_cli_invocations` `test_invoked_cold`: `--version` importing telemetry, settings, or the array package at start (`wall_ns`, `resident_peak_bytes`)
- `bench_telemetry_entries` `test_logger_disabled`: disabled entry merging context or formatting before its level check (`wall_ns`)
- `bench_telemetry_entries` `test_handler_formatted`, `test_relayed`: redaction walking an entry once per credential key, or relay decoding child output before splitting lines (`wall_ns`)
- `bench_imaging_buffers`: depth coding or the OpenImageIO crossing copying the plate once per channel (`wall_ns`, `peak_bytes`)
- `bench_imaging_calibration`: patch means read pixel by pixel, or the matrix fit solving every outlier pass from scratch (`wall_ns`)
- `bench_imaging_comparison`: `Comparison.of` copying a strided view contiguous, or forming the display image once per measure (`wall_ns`, `instructions`)
- `bench_imaging_documents`: layer data or the composite encoded twice per write (`wall_ns`)
- `bench_imaging_film`: `Film.developed` working in `float64` over the whole plate, or the bake developing node by node (`wall_ns`, `instructions`)
- `bench_imaging_images`: eXR writes or reads passing through a `float64` copy of the plate (`wall_ns`, `written_bytes`)
- `bench_imaging_integration`: footprint or population integration supersampling in place of the exact per-pixel mean (`wall_ns`)
- `bench_imaging_lenses`: undistortion solving each position alone in place of one vectorized pass (`wall_ns`)
- `bench_imaging_lighting`: lighting read passing over the plate once per light (`wall_ns`)
- `bench_imaging_luts`: cube bake or split applying the pipeline node by node in place of one batched apply (`wall_ns`)
- `bench_imaging_metering`: metering, histograms, or the chromaticity scope converting the plate once per channel or bin (`wall_ns`, `instructions`)
- `bench_imaging_multilayer`: pass read decoding every part, or the fingerprint hashing pixels row by row (`wall_ns`)
- `bench_imaging_panoramas`: mapping building a rotation per pixel (`wall_ns`)
- `bench_imaging_processors`: equal conversions missing the config's processor cache, or a cold build reading the config again (`wall_ns`)
- `bench_imaging_tiles`: grain filtered spatially in place of the frequency domain, or the pupil transformed per wavelength again (`wall_ns`, `peak_bytes`)
- `bench_rendering_queue`: queue decode, step expansion, or a progress poll scanning every job per render (`wall_ns`)
- `bench_rendering_references`: reference rasterizing pixel by pixel (`wall_ns`)
- `bench_rendering_solar`: sun positions evaluated minute by minute in place of vectorized, or day events stepped in place of solved (`wall_ns`)
- `bench_extension_canvas`: overlay drawing one batch per label (`wall_ns`)
- `bench_extension_compositor`: layer rows joined by scanning the stack group, or a placed grade rewriting every node of the stack (`wall_ns`)
- `bench_extension_evaluation`: update handlers walking every object per depsgraph update, or a warm raycast rebuilding its BVH (`wall_ns`)
- `bench_extension_images`: pixels moved through Python sequences in place of `foreach_get` and `foreach_set` buffers (`wall_ns`, `peak_bytes`)
- `bench_extension_nodes`: reconciliation rebuilding groups it finds unchanged, or reading unowned groups past their mark (`wall_ns`)
- `bench_extension_routing`: routing reconciliation recreating passes and File Output nodes already in place (`wall_ns`)
- `bench_extension_snapshots`: capture, projection, or restore touching owners whose state is unchanged (`wall_ns`)
- `bench_extension_undo`: extension handlers writing datablocks on undo push, step, save, or load (`wall_ns`)
- `bench_darkroom_capture`: darkroom render rebuilding the scene or its kernels per capture (`wall_ns`, `render_ns`)
- `bench_darkroom_compositor`, `bench_darkroom_stacks`: regime or stack rebuild recreating compositor nodes it could keep (`wall_ns`)
- `bench_darkroom_eevee`: eEVEE renders or viewport redraws compiling shaders again past warmup (`wall_ns`)
- `bench_darkroom_previews`: tiles rendered through a scene rebuilt per tile (`wall_ns`)
- `bench_darkroom_queue`: supervisor polling or writing progress per frame in place of per render (`wall_ns`)
- `bench_darkroom_temporal`: temporal blend copying each neighbor frame before mixing (`wall_ns`, `peak_bytes`)
