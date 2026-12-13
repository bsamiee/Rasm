# [PYTHON_BENCHMARKS]

Guide to benchmarks of Rasm's Python libraries and of the code Blender's embedded interpreter loads: packages, layout, workloads, measurements, Nx integration, and patterns.

## [01]-[PACKAGES]

Each suite declares `rasm-testing[bench]` through its uv root's `bench` group, which brings `pytest-benchmark` and `pytest-memray`:

| [INDEX] | [PACKAGE]                 | [ROLE]                                                                          |
| :-----: | :------------------------ | :------------------------------------------------------------------------------ |
|  [01]   | `pytest-benchmark`        | Calibrated rounds, precision stop, raw-sample JSON, `extra_info` metrics        |
|  [02]   | `pytest-memray`, `memray` | `limit_memory`, `limit_leaks`, and `limit_leaked_objects` budgets               |
|  [03]   | `tracemalloc`, `gc`       | Python heap peak and collections of one call                                    |
|  [04]   | `rasm.testing.bench`      | Fixture protocol, digests, Darwin `proc_pid_rusage` counters, footprint budgets |
|  [05]   | `rasm.blender_host.bench` | Scene builders, Cycles devices, `--debug-cycles` log metrics                    |
|  [06]   | `profiling.sampling`      | Standard-library sampling profiler for reading a regression, never a gate       |
|  [07]   | `py-spy`                  | Sampling profiler for a Blender process, whose interpreter lacks the former     |

`pytest-benchmark` runs inside the pytest session a suite already holds, so fixtures, `parametrize` ids, markers, the Blender host plugin, and memray share one process and one collection. `benchmark(fn)` returns the result for an oracle check, and `benchmark.pedantic(target, setup=..., rounds=..., warmup_rounds=...)` keeps setup out of every round. `--benchmark-json` writes every round's time in `stats.data` whether or not `--benchmark-save-data` is set, as that flag affects `--benchmark-save` alone. `--benchmark-precision` with `--benchmark-confidence` stops a case once the normal-quantile margin of its mean falls within the stated fraction, but only inside the round cap `max(ceil(--benchmark-max-time / round), --benchmark-min-rounds)`. Benchmarks under `pytest-xdist` disable themselves.

Rejected packages:

| [INDEX] | [PACKAGE]         | [REASON]                                                                                           |
| :-----: | :---------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | `pyperf`          | Workers spawn `sys.executable`, which inside Blender is a bare interpreter without `bpy`; t-test   |
|  [02]   | `asv`             | Builds its own environments past uv, stores results per machine, no pytest fixtures or host plugin |
|  [03]   | `pytest-codspeed` | Blocks `pytest_benchmark` once enabled, simulation needs CodSpeed's runner and Valgrind on Linux   |
|  [04]   | `scalene`         | Lags interpreter releases, profiles in place of measuring                                          |
|  [05]   | `richbench`       | Unmaintained                                                                                       |
|  [06]   | `timeit` loops    | No calibration, rounds, raw export, or fixtures                                                    |

`pyperf --in-process` runs inside Blender, but its comparison stops at a Student t-test and its JSON has no consumer in Rasm. pyperf's lasting point is its process model: values from one process share one memory layout, so a sample from one process understates run-to-run variance, and `paired` rounds take that model with one fresh process per round. `pytest-memray --fail-on-increase` keeps a per-test baseline beside Rasm's stored baselines, so the flag stays off.

## [02]-[LAYOUT]

One benchmark project per library category, and one per unit the Blender uv root separates:

```text
tests/benchmarks/python/
├── libraries/                root uv workspace, library interpreter, headless
│   └── <category>/           rasm-bench-<category>: bench_<library>_<module>.py
└── blender/                  Blender uv root, Blender's embedded interpreter
    ├── libraries/            rasm-bench-blender-libraries: headless, one folder per library inside
    ├── extension/            rasm-bench-extension: inside Blender, `nx.json` suites row
    └── <product>/            rasm-bench-<product>: a Blender extension product inside Blender
tests/support/python/testing/bench.py          rasm.testing.bench
tests/support/python/blender_host/bench/       rasm.blender_host.bench: scenes, devices, cycles_log
```

Projects are virtual uv members: a `pyproject.toml` without `[build-system]`, one dependency row per package with its comment, the library under test among them. A folder level below a domain folder stays out, as the `@rasm/nx-python` test-run ignore globs cover one nesting level. Shared workload builders belong to `rasm.testing` or `rasm.blender_host.bench.scenes`, and a builder one suite reads sits in that suite's `conftest.py`.

Names inside a suite:
- Files: `bench_<library>_<module>.py`, the module named without its leading underscore, matching the `bench_*.py` glob every executor passes
- Functions: `test_<subject>_<operation>` in the library's own words (`test_tree_diff`, `test_binary_shaped`, `test_comparison_of`)
- Memory budgets: `test_<subject>_<operation>_memory` beside the case it bounds, with ids `peak`, `leaks`, and `objects`
- Parameter ids: `<axis>=<value>` per axis (`owners=10000`, `keys=shuffled`), which stack as `[keys=shuffled-owners=10000]`
- `extra_info` keys: canonical names of gate.md [07] (`peak_bytes`, `instructions`), `digest` for the output hash
- Sections: `[CONSTANTS]` for cases, `[OPERATIONS]` for builders, `[COMPOSITION]` for fixtures, `[BENCHMARKS]` holding `[TIMING]` and `[MEMORY]`

Benchmark identity is pytest-benchmark's `fullname`, the node id relative to pytest's root directory. A rename, a move, or a changed root directory starts a new series, and the gate refuses the old name's absence as missing baseline coverage until `bench -c update` records the new one.

## [03]-[WORKLOADS]

Benchmarks measure one Rasm operation on input shaped like production input, at sizes crossing a cost boundary, with an oracle outside the timed rounds:
- Inputs come from the field: marked Perso-Arabic text, 1920x1080 and 3840x2160 float32 plates, 10,000-key owner trees, real EXR channel sets
- Sizes span a boundary the operation crosses: L2, L3, and DRAM working sets, one versus many calls, cold versus warm caches
- Distributions vary on an axis the operation branches on alone: key order, escape density, strided views, subnormal values
- Seeds are literals at the case (`seed=42`) fed to `numpy.random.default_rng` or `fixture_word`, and builders gain cases by appending alone
- Timed callables return their result, and the test checks it by reference, property, or relation before writing `extra_info["digest"]`
- Lazy results get consumed inside the timed callable (`tuple(map(f, xs))`), since a returned generator or `map` measures nothing
- NumPy slicing and `reshape` return views without work, and a timed callable ending on a view forces it (`np.ascontiguousarray`) or reduces it
- Literal arithmetic (`2**20`) folds at compile time, and inputs come from fixtures in place of literals in the callable
- Caches (`functools.cache`, OCIO processors, HarfBuzz faces) return warm hits after round one, and cold cases clear them in setup
- `lazy import` statements and adaptive specialization move cost into early rounds, which warmup keeps out of samples
- Fixtures build immutable inputs, and `pedantic(setup=...)` builds state an operation consumes (a deleted file, a tagged depsgraph)

Each fresh process gives one median per case, and `paired` tests those medians per pair, so in-process rounds set each median's precision:
- `--benchmark-precision=0.02` at `--benchmark-confidence=0.99` holds the mean's margin within 2%, under the 5% `minDeltaRatio`
- `--benchmark-max-time=30` lifts the round cap past 42 rounds for any case under 0.7 s at CV 5%, so precision decides the stop
- `pedantic` skips calibration and precision, so cases state `rounds=30`
- `rounds=3` and `rounds=5` leave a median's standard error at 2.8% to 3.6% at CV 5%, past half the 5% `minDeltaRatio`

Noise sources and their controls:

| [INDEX] | [SOURCE]                      | [HOST]   | [CONTROL]                                                                |
| :-----: | :---------------------------- | :------- | :----------------------------------------------------------------------- |
|  [01]   | P-core and E-core scheduling  | `darwin` | `p_core_ratio` at or above 0.98, run refused below                       |
|  [02]   | Spotlight, backups            | `darwin` | One benchmark task at a time on owner's Mac                              |
|  [03]   | Frequency scaling, turbo, SMT | `linux`  | Timing on owner's Mac alone, through `paired`                            |
|  [04]   | Memory layout of one process  | Both     | Fresh process per paired round                                           |
|  [05]   | Inherited `PYTHON*` variables | Both     | Executor strips `PYTHON*` and sets its own, as `BlenderProfile` does     |
|  [06]   | Hash seed                     | Both     | `PYTHONHASHSEED=0`, read by Blender only under `--python-use-system-env` |
|  [07]   | Thread pools                  | Both     | `OMP`, `OPENBLAS`, `VECLIB`, `OIIO` threads at 1                         |
|  [08]   | Garbage collection mid-round  | Both     | `--benchmark-disable-gc`, `gc.collect()` before and after each case      |
|  [09]   | Plugin overhead               | Both     | `-p no:randomly`, timeout off, Blender host refuses either one active    |
|  [10]   | Interpreter and Blender build | Both     | `sys.version`, build flags, and Blender build hash in `<toolchain>`      |

Blender's embedded Python ignores environment variables: under `--background` it reports `sys.flags.ignore_environment` 1 and a random hash seed, and with `--python-use-system-env` it reads `PYTHONHASHSEED=0` and hashes as a standalone interpreter does. `BlenderProfile.create` strips every `PYTHON*` variable before the pinned ones, so bench and viewport modes pass `--python-use-system-env` and pin `PYTHONNOUSERSITE=1` against the user site-packages the flag enables.

Interpreter build defines a series: the JIT runs between 15% slower and twice as fast per benchmark, and the tail-calling interpreter, PGO, and free threading shift every case, so another build records another series. A free-threaded or JIT suite enters as its own Nx configuration once a product deploys that interpreter, its suite name holding the variant, its free-threaded cases sweeping threads from 1 to the P-core count with `sys._is_gil_enabled()` asserted false, and `PYTHON_JIT` or `PYTHON_GIL` pinned by the executor.

## [04]-[MEASUREMENTS]

Metrics beyond wall time enter `benchmark.extra_info` as flat finite numbers, from a pass outside the timed rounds:

| [INDEX] | [METRIC]                                 | [SOURCE]                                                 | [HOSTS]     | [CLASS] |
| :-----: | :--------------------------------------- | :------------------------------------------------------- | :---------- | :------ |
|  [01]   | `peak_bytes`                             | `tracemalloc` peak over the traced start of one call     | All         | Exact   |
|  [02]   | `alloc_count`                            | `memray.Tracker` capture read by `FileReader`, per call  | Not Windows | Exact   |
|  [03]   | `gen0_collections` to `gen2_collections` | `gc.get_stats()` collections per generation in the pass  | All         | Sampled |
|  [04]   | `instructions`                           | `proc_pid_rusage` `RUSAGE_INFO_V6` delta per call        | `darwin`    | Sampled |
|  [05]   | `cycles`                                 | Same pass, `ri_cycles` delta per call                    | `darwin`    | Timing  |
|  [06]   | `written_bytes`                          | `ri_diskio_byteswritten` delta, `/proc/self/io` on Linux | Not Windows | Sampled |
|  [07]   | `resident_peak_bytes`                    | `os.wait4` rusage of a cold-start subprocess             | Not Windows | Sampled |
|  [08]   | `resident_peak_bytes`, `footprint_bytes` | Session `ru_maxrss` and `phys_footprint`                 | Blender     | Sampled |
|  [09]   | Undo bytes, datablock counts             | Session undo memory and datablock totals                 | Blender     | Sampled |
|  [10]   | `render_ns`, `render_sample_ns`          | `--debug-cycles` render time and time per sample         | Blender     | Timing  |
|  [11]   | `render_peak_bytes`                      | `--debug-cycles` device peak                             | Blender     | Sampled |

Measurement rules:
- `tracemalloc` and counter passes run apart, as tracing hooks add instructions to every allocation
- `tracemalloc` sees PyMem and PyObject allocations alone, and native buffers (NumPy, OpenImageIO, Blender) need memray or footprint readings
- `peak_bytes` and `alloc_count` are exact for one build, as the executor pins the hash seed and thread pools
- `ru_maxrss` counts bytes on macOS and KiB on Linux, and readers convert at the source
- Memory budgets run in `bench -c memory`: `limit_memory("<n> MB")` bounds peak, `limit_leaks("0 B", filter_fn=...)` bounds native and allocator leaks
- `limit_leaked_objects(filter_fn=...)` fails on Python objects surviving the test, on interpreters providing `track_object_lifetimes`
- `fixture_cache_filter` names each bounded cache by builder function or native frame prefix, and a filter without a stated cache hides a leak
- Blender sessions add one `__session__` entry from `session-exit.json` and `metrics.json`, and `-c gpu` adds Cycles device metrics
- Render series take prefix `render_`, as `cycles_` collides with CPU `cycles`, and GPU cases render once per paired round
- Blender's Python API has no GPU timer query, and `-c viewport` cases time `bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=<n>)`

Profilers read a regression the gate reported, from a run the gate never reads:
- `-c profile` runs the timed suite under `profiling.sampling run --binary -o <outputDir>/<suite>.<commit>.bin -m pytest`, ungated
- `replay` turns a capture into `--flamegraph`, `--gecko`, or `--heatmap`, and `--diff-flamegraph <earlier>.bin` renders the change between commits
- `--opcodes` shows specialized and deoptimized bytecode, `--mode cpu` drops waiting threads, and `--subprocesses` follows cold-start cases
- `profiling.sampling` needs root on macOS (`sudo -E`), as `run` reads its child through the remote debugging interface
- Blender's embedded interpreter predates `profiling.sampling` and takes `sudo py-spy record --pid <pid>`, without `--native` on macOS
- `--benchmark-cprofile=tottime` prints a deterministic `profiling.tracing` profile of one round inside a run
- `pytest --memray --memray-bin-path <dir>` keeps the aggregated captures for `memray flamegraph`

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-python` infers target `bench` on each member holding `bench_*.py` that no Blender manifest reaches, tagged `bench:headless`. `@rasm/nx-blender` infers `bench` on each `nx.json` `suites` row, tagged `bench:host` with `metadata.host` `blender`:

| [INDEX] | [COMMAND]                       | [RUNS]                                                                     |
| :-----: | :------------------------------ | :------------------------------------------------------------------------- |
|  [01]   | `nx bench <project>`            | Fresh-process rounds, `extra_info` counts against the stored baseline      |
|  [02]   | `nx bench <project> -c smoke`   | `--benchmark-disable`, one call per case with every oracle and digest      |
|  [03]   | `nx bench <project> -c memory`  | `-m "limit_memory or limit_leaks or limit_leaked_objects"` under memray    |
|  [04]   | `nx bench <project> -c update`  | Count rounds recorded as baseline through the ratchet                      |
|  [05]   | `nx bench <project> -c paired`  | Merge-base and head rounds alternating in fresh processes                  |
|  [06]   | `nx bench <project> -c profile` | Sampling capture of one timed run, gate closed                             |
|  [07]   | `nx bench <suite> -c gpu`       | Blender with `--gpu-backend` resolved per OS, `--debug-cycles`             |
|  [08]   | `nx bench <suite> -c viewport`  | Windowed Blender, `blender_ui` generator cases, suite `<project>-viewport` |

Each pytest process passes `--benchmark-only --benchmark-warmup=on --benchmark-disable-gc --benchmark-precision=0.02 --benchmark-confidence=0.99 --benchmark-min-rounds=10 --benchmark-max-time=30 --benchmark-json <out>`, with `cache: false` and `parallelism: false`. Hosted runs start `rasm-blender-pytest` from `rasm-blender-host`, which installs the packed extension, runs pytest inside `blender --background` with the same flags, and writes `pytest.xml`, `benchmark.json`, and `session-exit.json`. Default runs take r rounds per side with `2 / C(2r, r) < alpha / m` for m sampled `extra_info` series, and one round where a project holds exact counts alone.

`pytest-benchmark` opens its storage during startup, including smoke runs and collection. Direct pytest uses `benchmark_storage` from the root `pyproject.toml` when the plugin is loaded. Nx passes each project's output directory, and Blender passes its session artifact directory. An explicit `--benchmark-storage` overrides the pytest configuration.

Export path into the gate:
1. `Pytest.entries` reads `fullname`, `stats.data` seconds as `wall_ns` samples, finite `extra_info` values under their [04] names, and `digest`
2. `Pytest.entries` decodes `machine_info` (`python_version`, `python_build`, `Py_GIL_DISABLED`, JIT state) into `host` and `<toolchain>`
3. `Pytest.entries` refuses nested or non-finite `extra_info` values and a changed `stats.iterations`, naming the key or case
4. `extra_info` rates (`ops_per_second`, `fps`) go to run context, never `Suite` metrics
5. Executors read JUnit totals, as pytest-benchmark's JSON omits errored benchmarks and never records skipped ones
6. Blender decoding adds the `__session__` and `render_*` series, records `blender_build_hash`, and refuses a session with `p_core_ratio` below 0.98
7. `BenchGate` refuses entries marked errored, skipped, or empty, and refuses forwarded arguments (`-k`) against a baseline

Paired runs:
- Executor writes `git archive <base>` into `.artifacts/bench/paired/<sha>/` and runs `uv sync --locked --offline` from its `uv.lock`
- One round is one fresh pytest process per side with the flags above, each case's value the median of its `stats.data`
- Rounds run in ABBA order, and pairs with differing `fullname` sets or `stats.iterations` are refused
- Pairs number `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` for m timed series in the project, per gate.md [03]
- Blender suites pack base and head extensions from their trees and alternate `blender --background` sessions on one Blender build
- `-c gpu` and `-c viewport` pair sessions the same way, as their render and redraw series are timing
- Blender suites raise `minDeltaRatio` only through an A/A paired run in the ledger

Runners per configuration:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                                             |
| :-----: | :---------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | Hosted `ubuntu-26.04`, x86-64 | `smoke` and `memory` of affected `bench:headless`, exact `extra_info` counts |
|  [02]   | Owner's Mac, `macbook-hosts`  | `paired`, sampled counts with `instructions`, `blender` host suites          |

Hosted `ubuntu-26.04-arm` and Derby run no Python configuration, as exact counts run on x86-64 and `instructions` reads `proc_pid_rusage`.

## [06]-[PATTERNS]

One parameterized case per operation, result checked by a relation oracle, digest and cost metrics outside the rounds:

```python
@pytest.mark.parametrize("owners", [pytest.param(100, id="owners=100"), pytest.param(10_000, id="owners=10000")])
@pytest.mark.parametrize("edited", [pytest.param(0.01, id="edited=1%"), pytest.param(0.25, id="edited=25%")])
def test_tree_diff(benchmark: BenchmarkFixture, owners: int, edited: float) -> None:
    before = owner_tree(owners, seed=137)
    after = edited_tree(before, share=edited, seed=139)
    edits = benchmark(diff, before, after)
    assert merge(before, edits) == after
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(edits, order="deterministic")), **counted(partial(diff, before, after), calls=16)}
```

`owner_tree` and `edited_tree` are suite builders, and `counted` is the counter pass below.

Counter pass in `rasm.testing.bench`, refusing a pass below the `p_core_ratio` floor:

```python
def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    gc.collect()
    before, _, after = darwin_counters(), tuple(run() for _ in range(calls)), darwin_counters()
    match before, after:
        case DarwinCounters(), DarwinCounters() if after.pcycles - before.pcycles < 0.98 * (after.cycles - before.cycles):
            pytest.fail(f"p_core_ratio: below 0.98 across {calls} calls", pytrace=False)
        case DarwinCounters(), DarwinCounters():
            return {"instructions": (after.instructions - before.instructions) / calls, "cycles": (after.cycles - before.cycles) / calls}
        case _:
            return {}
```

State an operation consumes enters through `pedantic` setup, with fixed rounds:

```python
def test_record_file_written(benchmark: BenchmarkFixture, tmp_path: Path, records: int) -> None:
    batch = record_batch(records, seed=42)
    store = RecordFile(path=tmp_path / "batch.json", decoder=msgspec.json.Decoder(Batch))

    def fresh() -> tuple[tuple[Batch], dict[str, object]]:
        store.path.unlink(missing_ok=True)
        return (batch,), {}

    benchmark.pedantic(lambda value: settled(store.written(value)), setup=fresh, rounds=30, warmup_rounds=3)
    assert settled(store.read()) == batch
```

`record_batch` and `Batch` are suite declarations. Hosted cases follow the same form inside Blender, with the depsgraph tagged in setup:

```python
@pytest.mark.parametrize("objects", [pytest.param(100, id="objects=100"), pytest.param(5000, id="objects=5000")])
def test_view_layer_update(benchmark: BenchmarkFixture, scene: bpy.types.Scene, objects: int) -> None:
    field = build_instanced_field(scene, object_count=objects, mesh_cuts=8)
    before = datablock_counts()
    benchmark.pedantic(bpy.context.view_layer.update, setup=partial(tagged, field), rounds=30, warmup_rounds=2)
    assert len(instances(bpy.context.evaluated_depsgraph_get())) == objects
    assert datablock_counts() == before
```

`tagged` moves each object by one step and calls `update_tag()`. Memory budgets pair with their timed case, one id per budget kind:

```python
@pytest.mark.parametrize("repeats", [
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory("12 MB")),
    pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint))),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects(filter_fn=lambda kept: not isinstance(kept, msgspec.json.Decoder))),
])
def test_record_file_read_memory(stored: RecordFile[Batch], expected: Batch, repeats: int) -> None:
    assert all(settled(stored.read()) == expected for _ in range(repeats))
```

Anti-patterns and their rebuild:

| [INDEX] | [ANTI_PATTERN]                                         | [REBUILD]                                                      |
| :-----: | :----------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Ids `easy`, `hard`, `mid`                              | `<axis>=<value>` ids naming each size and distribution         |
|  [02]   | One size per case                                      | Sizes on each side of the cost boundary                        |
|  [03]   | Strided and subnormal cases inside a size sweep        | Separate test per kind, each with its own sweep                |
|  [04]   | `pedantic(rounds=5)`                                   | `rounds=30`, a median precise against `minDeltaRatio`          |
|  [05]   | Pydantic, OTel no-op, or ICU measured beside Rasm code | Rasm call site measured, library choice settled outside suites |
|  [06]   | CPU and GPU parity assertion as a benchmark            | Test under `tests/libs`, benchmark keeps its oracle            |
|  [07]   | `extra_info["hyperfine"] = {...}`                      | Flat finite metrics, `os.wait4` rusage for child processes     |
|  [08]   | Metric named `ops_per_second` beside wall time         | Cost metric (`instructions`, `*_bytes`), rate in run context   |
|  [09]   | Input built inside the timed callable                  | Fixture, or `pedantic` setup for consumed state                |
|  [10]   | Generator or view returned from the callable           | `tuple(...)` or a reduction inside the callable                |
|  [11]   | Cached function timed after round one                  | Cache cleared in setup, or the uncached inner function         |
|  [12]   | `time.time()` loop with a mean                         | `benchmark` rounds on `time.perf_counter`                      |
|  [13]   | Budget filter naming no cache                          | `fixture_cache_filter` naming each bounded cache               |
|  [14]   | `sys.getallocatedblocks()` delta as a leak metric      | `limit_leaked_objects`, which names each surviving object      |
|  [15]   | `set[str]` iteration in a hosted workload              | Sorted keys, or `--python-use-system-env` with the pinned seed |
|  [16]   | Profiler attached during a gated run                   | `-c profile`, which the gate never reads                       |
