# [PYTHON_BENCHMARKS]

`pytest-benchmark` suites under `tests/benchmarks/python/` measure Python libraries and code Blender's interpreter loads. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names.

## [01]-[PACKAGES]

Suites declare `rasm-testing[bench]` in their uv root's `bench` group, which brings `pytest-benchmark` and `pytest-memray`. Rejected packages:

| [INDEX] | [PACKAGE]         | [REASON]                                                                |
| :-----: | :---------------- | :---------------------------------------------------------------------- |
|  [01]   | `pyperf`          | Workers start `sys.executable`, an interpreter without `bpy` in Blender |
|  [02]   | `asv`             | Builds environments outside uv, with no pytest fixtures                 |
|  [03]   | `pytest-codspeed` | Blocks `pytest-benchmark`, and needs its vendor's runner                |

`pytest-memray --fail-on-increase` stays off, as it keeps a second baseline store.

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
- Files take `bench_<library>_<module>.py`, and functions `test_<subject>_<operation>`, with `_memory` appended for a memory budget
- Parameter ids take `<axis>=<value>` (`owners=10000`)
- Case ids are pytest node ids, so a rename or move needs a new baseline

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
- `fixture_cache_filter` names each bounded cache a leak budget ignores
- Passes return nothing under `-c smoke`
- `traced` misses native buffers, which take a memory budget

## [04]-[RUNS]

`@rasm/nx-python` infers `bench` for members holding `bench_*.py`, and `@rasm/nx-blender` for `suites` rows, which have no `paired` configuration:

| [INDEX] | [CONFIGURATION] | [RUNS]                                                | [PROJECTS]           |
| :-----: | :-------------- | :---------------------------------------------------- | :------------------- |
|  [01]   | `memory`        | `pytest-memray` budgets alone                         | Headless             |
|  [02]   | `gpu`           | Blender on the GPU backend of its OS, with Cycles log | Blender              |
|  [03]   | `viewport`      | Windowed Blender                                      | Rows with `ui: true` |

- `-c gpu --updateBaseline` and `-c viewport --updateBaseline` record the baselines of both configurations
- Executor pins `PYTHONHASHSEED`, and `OMP_NUM_THREADS`, `OPENBLAS_NUM_THREADS`, and `VECLIB_MAXIMUM_THREADS` at 1
- Root `pyproject.toml` `benchmark_storage` serves direct pytest runs, and Nx passes each project's output folder
- `rasm-blender-pytest` installs the packed extension and runs pytest inside Blender with `--python-use-system-env`, so the hash seed holds
- Blender sessions add a `__session__` entry with resident, undo, and footprint memory, writing to `.artifacts/bench/blender/`
- Cases rendering through Cycles under `gpu` add `render_ns`, `render_sample_ns`, and `render_peak_bytes` of each measured render
