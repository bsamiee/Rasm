# [PYTHON_BENCHMARKS]

Benchmarks of Rasm's Python 3.15 libraries and of the Python 3.13 code Blender's embedded interpreter loads: packages, layout, workloads, measurements, Nx and ledger integration, patterns, and the benchmark list the rebuild follows.

## [01]-[PACKAGES]

Each suite declares `rasm-testing[bench]` through its uv root's `bench` group, which brings `pytest-benchmark` and `pytest-memray`:

| [INDEX] | [PACKAGE]                 | [ROLE]                                                                          |
| :-----: | :------------------------ | :------------------------------------------------------------------------------ |
|  [01]   | `pytest-benchmark`        | Calibrated rounds, precision stop, raw-sample JSON, `extra_info` metrics        |
|  [02]   | `pytest-memray`, `memray` | `limit_memory`, `limit_leaks`, and `limit_leaked_objects` budgets               |
|  [03]   | `tracemalloc`, `gc`       | Python heap peak and collections of one call                                    |
|  [04]   | `rasm.testing.bench`      | Fixture protocol, digests, Darwin `proc_pid_rusage` counters, footprint budgets |
|  [05]   | `rasm.blender_host.bench` | Scene builders, Cycles devices, `--debug-cycles` log metrics                    |
|  [06]   | `profiling.sampling`      | Python 3.15 sampling profiler for reading a regression, never a gate            |
|  [07]   | `py-spy`                  | Sampling profiler for a Blender process, which runs Python 3.13                 |

`pytest-benchmark` runs inside the pytest session a suite already holds, so fixtures, `parametrize` ids, markers, the Blender host plugin, and memray share one process and one collection. `benchmark(fn)` returns the result for an oracle check, and `benchmark.pedantic(target, setup=..., rounds=..., warmup_rounds=...)` keeps setup out of every round. `--benchmark-json` writes every round's time in `stats.data` whether or not `--benchmark-save-data` is set, as that flag affects `--benchmark-save` alone. `--benchmark-precision` with `--benchmark-confidence` stops a case once the normal-quantile margin of its mean falls within the stated fraction, but only inside the round cap `max(ceil(--benchmark-max-time / round), --benchmark-min-rounds)`. Benchmarks under `pytest-xdist` disable themselves.

Rejected packages:

| [INDEX] | [PACKAGE]         | [REASON]                                                                                           |
| :-----: | :---------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | `pyperf`          | Workers spawn `sys.executable`, which inside Blender is a bare 3.13 without `bpy`; t-test compare  |
|  [02]   | `asv`             | Builds its own environments past uv, stores results per machine, no pytest fixtures or host plugin |
|  [03]   | `pytest-codspeed` | Blocks `pytest_benchmark` once enabled, simulation needs CodSpeed's runner and Valgrind on Linux   |
|  [04]   | `scalene`         | No 3.15 wheels, profiles in place of measuring                                                     |
|  [05]   | `richbench`       | Unmaintained since its 2022 release                                                                |
|  [06]   | `timeit` loops    | No calibration, rounds, raw export, or fixtures                                                    |

`pyperf --in-process` runs inside Blender, but its comparison stops at a Student t-test and its JSON has no consumer in Rasm. pyperf's lasting point is its process model: values from one process share one memory layout, so a sample from one process understates run-to-run variance. Timed headless runs take that model through fresh-process rounds in the executor (`[05]`), and the gate already tests rounds as clusters. `pytest-memray --fail-on-increase` keeps its own per-test baseline, and Rasm's one baseline store is the ledger, so the flag stays off.

## [02]-[LAYOUT]

One benchmark project per build unit a uv root or host separates, with folders inside an aggregate following `tests/libs/python`:

```text
tests/benchmarks/python/
├── libraries/                rasm-libraries-bench: root uv workspace, Python 3.15, headless
│   ├── pyproject.toml
│   ├── data/                 bench_records_<module>.py
│   ├── graphics/             bench_typography_<module>.py
│   └── runtime/              bench_cli_<module>.py, bench_telemetry_<module>.py
└── blender/                  Blender uv root, Python 3.13
    ├── libraries/            rasm-blender-libraries-bench: headless, imaging/ and rendering/ inside
    ├── extension/            rasm-extension-bench: inside Blender, `nx.json` suites row
    └── darkroom/             rasm-darkroom-bench: Darkroom extension inside Blender
tests/support/python/testing/bench.py          rasm.testing.bench
tests/support/python/blender_host/bench/       rasm.blender_host.bench: scenes, devices, cycles_log
```

Projects are virtual uv members: a `pyproject.toml` without `[build-system]`, one dependency row per package with its comment, the library under test among them. `blender/libraries/` replaces `blender/imaging/`, which holds `rasm.rendering` benchmarks under an imaging name. A folder level below a domain folder stays out, as the `@rasm/nx-python` test-run ignore globs cover one nesting level. Shared workload builders belong to `rasm.testing` or `rasm.blender_host.bench.scenes`, and a builder one suite reads sits in that suite's `conftest.py`.

Names inside a suite:
- Files: `bench_<library>_<module>.py`, the module named without its leading underscore, matching the `bench_*.py` glob every executor passes
- Functions: `test_<subject>_<operation>` in the library's own words (`test_tree_diff`, `test_binary_shaped`, `test_comparison_of`)
- Memory budgets: `test_<subject>_<operation>_memory` beside the case it bounds, with ids `peak`, `leaks`, and `objects`
- Parameter ids: `<axis>=<value>` per axis (`owners=10000`, `keys=shuffled`), which stack as `[keys=shuffled-owners=10000]`
- `extra_info` keys: `snake_case` with the unit last (`alloc_peak_bytes`, `instructions`), `digest` for the output hash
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
- Rasm libraries' `lazy import` statements and adaptive specialization move cost into early rounds, which warmup keeps out of samples
- Fixtures build immutable inputs, and `pedantic(setup=...)` builds state an operation consumes (a deleted file, a tagged depsgraph)

Rounds decide what the gate can detect. With noise `CV` (standard deviation over mean of one case's rounds) and effect floor `δ` (`minDeltaRatio`), a two-sided Mann-Whitney U at level `α` with 90% power needs `n ≈ 2(z₁₋α/₂ + z₀.₉)²(CV/δ)² / 0.955` rounds a side, 0.955 being its efficiency against a t-test under normal noise. At `α = 0.002` and `δ = 0.05` that is `16,000·CV²`. `--benchmark-precision=0.02` at `--benchmark-confidence=0.99` stops at `16,600·CV²` rounds, so a calibrated case that reaches precision has the rounds the gate needs, and one that hits the round cap first does not:
- `--benchmark-max-time=30` lifts the cap past 42 rounds for any case under 0.7 s at CV 5%, so precision decides the stop
- `pedantic` skips calibration and precision, and its `rounds` come from the formula: 30 rounds cover CV up to 4.3%
- Exact two-sided U cannot fall below `2 / C(2n, n)`, and Benjamini-Hochberg multiplies the smallest p by the family size m
- `2 / C(2n, n) < α / m` sets the floor: 10 rounds reach `α = 0.002` for m up to 184, and 7 rounds reach the Blender suites' `α = 0.05` for m up to 85
- Current `pedantic` cases with `rounds=3` and `rounds=5` can never regress on `median-regression`, at either level

Noise sources and their controls:

| [INDEX] | [SOURCE]                           | [HOST]   | [CONTROL]                                                                |
| :-----: | :--------------------------------- | :------- | :----------------------------------------------------------------------- |
|  [01]   | P-core and E-core scheduling       | `darwin` | `ri_pinstructions` share at or above 0.98, run refused below             |
|  [02]   | Thermal limits, Spotlight, backups | `darwin` | Owner's Mac runner on power, one benchmark task at a time                |
|  [03]   | Frequency scaling, turbo, SMT      | `linux`  | Wall time never gated on hosted runners                                  |
|  [04]   | Memory layout of one process       | Both     | Fresh-process rounds, tested as clusters                                 |
|  [05]   | Inherited `PYTHON*` variables      | Both     | Executor strips `PYTHON*` and sets its own, as `BlenderProfile` does     |
|  [06]   | Hash seed                          | Both     | `PYTHONHASHSEED=0`, read by Blender only under `--python-use-system-env` |
|  [07]   | Thread pools                       | Both     | `OMP`, `OPENBLAS`, `VECLIB`, `OIIO` threads at 1                         |
|  [08]   | Garbage collection mid-round       | Both     | `--benchmark-disable-gc`, `gc.collect()` before and after each case      |
|  [09]   | Plugin overhead                    | Both     | `-p no:randomly`, timeout off, Blender host refuses either one active    |
|  [10]   | Interpreter and Blender build      | Both     | Interpreter identity and Blender build hash in the baseline key          |

Blender's embedded Python ignores environment variables: under `--background` it reports `sys.flags.ignore_environment` 1 and a random hash seed, and with `--python-use-system-env` it reads `PYTHONHASHSEED=0` and hashes as a standalone interpreter does. `BlenderProfile.create` strips every `PYTHON*` variable before the pinned ones, so bench and viewport modes pass `--python-use-system-env` and pin `PYTHONNOUSERSITE=1` against the user site-packages the flag enables.

Rasm's interpreter is nixpkgs `python315`: GIL build, no JIT, no tail-calling interpreter, no PGO. JIT builds run between 15% slower and twice as fast per benchmark, and the tail-calling interpreter and PGO shift every case, so an interpreter of another build is another series. Free-threaded and JIT suites have no subject yet: Rasm's Python threads relay child output, wait on processes, and flush exporters, and no Rasm product deploys `python315FreeThreading` or a JIT build. A suite for either enters as its own Nx configuration once a product deploys that interpreter, its suite name holding the variant, its free-threaded cases sweeping threads from 1 to the P-core count with `sys._is_gil_enabled()` asserted false, and `PYTHON_JIT` or `PYTHON_GIL` pinned by the executor.

## [04]-[MEASUREMENTS]

Metrics beyond wall time enter `benchmark.extra_info` as flat finite numbers, from a pass outside the timed rounds:

| [INDEX] | [METRIC]                 | [SOURCE]                                                     | [HOSTS]     | [BUDGET]       |
| :-----: | :----------------------- | :----------------------------------------------------------- | :---------- | :------------- |
|  [01]   | `alloc_peak_bytes`       | `tracemalloc` peak over the traced start of one call         | All         | Ceiling        |
|  [02]   | `gc_collections`         | Sum of `gc.get_stats()` collections across the pass          | All         | Ceiling        |
|  [03]   | `allocations`            | `memray.Tracker` capture read by `FileReader`, per call      | Not Windows | Ceiling        |
|  [04]   | `instructions`, `cycles` | `proc_pid_rusage` `RUSAGE_INFO_V6` deltas per call           | `darwin`    | `instructions` |
|  [05]   | `written_bytes`          | `ri_diskio_byteswritten` delta, `/proc/self/io` on Linux     | Not Windows | Ceiling        |
|  [06]   | `child_maxrss_bytes`     | `os.wait4` rusage of a cold-start subprocess                 | Not Windows | Ceiling        |
|  [07]   | Session peaks            | `ru_maxrss`, `phys_footprint`, undo memory, datablock counts | Blender     | Ceiling        |
|  [08]   | `cycles_*`               | `--debug-cycles` render time, time per sample, device peak   | Blender     | Latency        |

Measurement rules:
- `tracemalloc` and counter passes run apart, as tracing hooks add instructions to every allocation
- `tracemalloc` sees PyMem and PyObject allocations alone, and native buffers (NumPy, OpenImageIO, Blender) need memray or footprint readings
- `ru_maxrss` counts bytes on macOS and KiB on Linux, and readers convert at the source
- Memory budgets run in `bench -c memory`: `limit_memory("<n> MB")` bounds peak, `limit_leaks("0 B", filter_fn=...)` bounds native and allocator leaks
- `limit_leaked_objects(filter_fn=...)` fails on Python objects surviving the test, tracked through `track_object_lifetimes` on Python 3.13.3 or later
- `fixture_cache_filter` names each bounded cache by builder function or native frame prefix, and a filter without a stated cache hides a leak
- Blender sessions add one `__session__` entry from `session-exit.json` and `metrics.json`, and `-c gpu` adds Cycles device metrics
- `cycles_*` series take one sample per render, and a single render reads as deterministic, so GPU cases render once per round
- Blender's Python API has no GPU timer query, and `-c viewport` cases time `bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=<n>)`

Profilers read a regression the gate reported, from a run the gate never reads:
- `-c profile` runs the timed suite under `profiling.sampling run --binary -o <outputDir>/<suite>.<commit>.bin -m pytest`, ungated
- `replay` turns a capture into `--flamegraph`, `--gecko`, or `--heatmap`, and `--diff-flamegraph <earlier>.bin` renders the change between commits
- `--opcodes` shows specialized and deoptimized bytecode, `--mode cpu` drops waiting threads, and `--subprocesses` follows cold-start cases
- `profiling.sampling` needs root on macOS (`sudo -E`), as `run` reads its child through the remote debugging interface
- Blender's embedded 3.13 interpreter predates `profiling.sampling` and takes `sudo py-spy record --pid <pid>`, without `--native` on macOS
- `--benchmark-cprofile=tottime` prints a deterministic `profiling.tracing` profile of one round inside a run
- `pytest --memray --memray-bin-path <dir>` keeps the aggregated captures for `memray flamegraph`

## [05]-[INTEGRATION]

`@rasm/nx-python` infers target `bench` on each member holding `bench_*.py` that no Blender manifest reaches, tagged `bench:headless`. `@rasm/nx-blender` infers `bench` on each `nx.json` `suites` row, tagged `bench:host` with `metadata.host` `blender`:

| [INDEX] | [COMMAND]                       | [RUNS]                                                                         |
| :-----: | :------------------------------ | :----------------------------------------------------------------------------- |
|  [01]   | `nx bench <project>`            | Timed fresh-process rounds, raw export, gate against the baseline, ledger rows |
|  [02]   | `nx bench <project> -c smoke`   | `--benchmark-disable`, one call per case with every oracle and digest          |
|  [03]   | `nx bench <project> -c memory`  | `-m "limit_memory or limit_leaks or limit_leaked_objects"` under memray        |
|  [04]   | `nx bench <project> -c update`  | Timed run recorded as baseline through the ratchet                             |
|  [05]   | `nx bench <project> -c profile` | Sampling capture of the timed run, gate closed                                 |
|  [06]   | `nx bench <suite> -c gpu`       | Blender with `--gpu-backend` resolved per OS, `--debug-cycles`                 |
|  [07]   | `nx bench <suite> -c viewport`  | Windowed Blender, `blender_ui` generator cases, suite `<project>-viewport`     |

Timed headless runs repeat pytest in fresh processes, `rounds` of them as the Vitest executor names its option, and merge each benchmark's per-process samples into the suite's `rounds`. Each process passes `--benchmark-only --benchmark-warmup=on --benchmark-disable-gc --benchmark-precision=0.02 --benchmark-confidence=0.99 --benchmark-min-rounds=10 --benchmark-max-time=30 --benchmark-json <out>`, with `cache: false` and `parallelism: false`. Hosted runs start `rasm-blender-pytest` from `rasm-blender-host`, which installs the packed extension, runs pytest inside `blender --background`, and writes `pytest.xml`, `benchmark.json`, and `session-exit.json`; the same timing flags pass to that one session, which today receives `--benchmark-json` alone.

Export path into the ledger:
1. `Pytest.entries` reads `fullname`, `stats.data` seconds as `wall_ns` samples, finite `extra_info` values as one-sample metrics, and `digest`
2. Name tokens set polarity: `throughput`, `ops`, `fps`, `per_second` read higher and other names lower, so cost metrics avoid rate names
3. Blender decoding adds the `__session__` and `cycles_*` series and refuses a run with P-core share below 0.98
4. `BenchGate` refuses entries marked errored, skipped, or empty, and refuses forwarded arguments (`-k`) against a baseline
5. `Policy.evaluateSuite` compares each metric to `<ecosystem>/<platform>-<arch>[-<gpu>]/<suite>.json`, then writes one row per metric
6. Rows of `tests/benchmarks/ledger/decision.tsv` hold both medians, `delta_pct`, `p_value`, `decision`, and the verdict reason in `notes`

Thresholds the executors set:

| [INDEX] | [SUITE]          | [ALPHA] | [MIN_DELTA] | [NOISE_FLOOR] | [TAIL] | [ALLOC] | [INSTRUCTIONS] |
| :-----: | :--------------- | :-----: | :---------: | :-----------: | :----: | :-----: | :------------: |
|  [01]   | Headless Python  |  0.002  |    0.05     |    500 ns     |  0.1   |  0.05   |     Unset      |
|  [02]   | Blender, CPU     |  0.05   |    0.08     |     1 ms      |  0.15  |  0.05   |      0.01      |
|  [03]   | Blender, GPU, UI |  0.05   |    0.10     |     50 µs     |  0.2   |  0.05   |      0.01      |

Verdicts read regressed (`zero-tolerance`, `alloc-ceiling`, `deterministic-regression`, `median-regression`, `tail-regression`, `stochastic-dominance`), improved, or unchanged, written as `revert`, `keep`, or `unchanged`. Single-process series take the exact U test up to `n₁·n₂ = 400` and its normal approximation past it. Series holding `rounds` take the gate's cluster bootstrap, with p no smaller than `2 / (B + 1)` for B resamples, B capped at 10,000. Benjamini-Hochberg adjusts p-values once a suite holds 10 or more timed metrics, so a lone regression among m timed metrics is detectable only while `m ≤ α·(B + 1) / 2`, which at `α = 0.002` is 10.

Decoder and gate defects the measurements above depend on:
- `Pytest.entries` sets no unit on `extra_info` metrics, so `allocToleranceBytes` never applies and `*_ns` or `*_s` metrics skip the noise floor
- `Pytest.entries` sets budget `ceiling` or, for a value of 0, `zero-tolerance`, choosing the budget from the observed value in place of the metric
- Budgets follow names: `*_bytes` take unit `bytes` and `ceiling`, `instructions`, `cycles` take `instructions`, `leaked_*` take `zero-tolerance`
- `Pytest.entries` drops `machine_info`, so `python_version`, `python_build`, `Py_GIL_DISABLED`, and JIT state never reach `host`
- `Pytest.entries` drops nested and non-finite `extra_info` values without a finding, where a refusal names the key
- `Pytest.entries` ignores `stats.iterations`, so a calibration change from 1 to k loops compares means of k calls against single calls
- Errored benchmarks leave pytest-benchmark's JSON and skipped ones never enter it, so headless skips pass silently
- `decodeBlenderBenchmark` drops `blender_version` and `blender_build_hash` from `session-exit.json`, so daily Blender builds compare across
- `Suite.resolvePath` keys baselines by platform, arch, and GPU alone, and interpreter or Blender build belongs in the key or refuses comparison
- `BenchGate` reads `digest` and never compares it, and a changed digest is a changed workload the gate refuses
- Headless `instructionMinDeltaRatio` takes the Blender value 0.01 once instruction metrics carry budget `instructions`
- Executors drop `--benchmark-save-data`, which `--benchmark-json` output never reads

`ci.yml` runs no Python `bench` target, and the rebuild adds these lanes:

| [INDEX] | [LANE]                        | [RUNNER]               | [TARGETS]                                    | [GATES]                          |
| :-----: | :---------------------------- | :--------------------- | :------------------------------------------- | :------------------------------- |
|  [01]   | Python · Linux                | Hosted `x86_64-linux`  | Affected `bench -c smoke`, `bench -c memory` | Oracles, digests, memray budgets |
|  [02]   | Host tests, suite `blender`   | Owner's Mac, `blender` | `bench`, `bench -c smoke` of `bench:host`    | Time, counters, session memory   |
|  [03]   | Benchmarks on the owner's Mac | Owner's Mac runner     | `bench` of affected `bench:headless`         | Time, counters, allocations      |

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

Counter pass in `rasm.testing.bench`, refusing a pass the E cores ran:

```python
def counted(run: Callable[[], object], /, *, calls: int) -> dict[str, float]:
    gc.collect()
    before, _, after = darwin_counters(), tuple(run() for _ in range(calls)), darwin_counters()
    match before, after:
        case DarwinCounters(), DarwinCounters() if after.pinstructions - before.pinstructions < 0.98 * (after.instructions - before.instructions):
            pytest.fail(f"P-core share below 0.98 across {calls} calls", pytrace=False)
        case DarwinCounters(), DarwinCounters():
            return {"instructions": (after.instructions - before.instructions) / calls, "cycles": (after.cycles - before.cycles) / calls}
        case _:
            return {}
```

State an operation consumes enters through `pedantic` setup, with rounds the gate can test:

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

| [INDEX] | [ANTI_PATTERN]                                         | [REBUILD]                                                        |
| :-----: | :----------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | Ids `easy`, `hard`, `mid`                              | `<axis>=<value>` ids naming each size and distribution           |
|  [02]   | One size per case                                      | Sizes on each side of the cost boundary                          |
|  [03]   | Strided and subnormal cases inside a size sweep        | Separate test per kind, each with its own sweep                  |
|  [04]   | `pedantic(rounds=5)`                                   | Rounds from noise and effect floor, at least 10                  |
|  [05]   | Pydantic, OTel no-op, or ICU measured beside Rasm code | Rasm call site measured, library choice settled outside suites   |
|  [06]   | CPU and GPU parity assertion as a benchmark            | Test under `tests/libs`, benchmark keeps its oracle              |
|  [07]   | `extra_info["hyperfine"] = {...}`                      | Flat finite metrics, `os.wait4` rusage for child processes       |
|  [08]   | Metric named `ops_per_second` beside wall time         | Cost metric (`instructions`, `*_bytes`), wall time already gated |
|  [09]   | Input built inside the timed callable                  | Fixture, or `pedantic` setup for consumed state                  |
|  [10]   | Generator or view returned from the callable           | `tuple(...)` or a reduction inside the callable                  |
|  [11]   | Cached function timed after round one                  | Cache cleared in setup, or the uncached inner function           |
|  [12]   | `time.time()` loop with a mean                         | `benchmark` rounds on `time.perf_counter`                        |
|  [13]   | Budget filter naming no cache                          | `fixture_cache_filter` naming each bounded cache                 |
|  [14]   | `sys.getallocatedblocks()` delta as a leak metric      | `limit_leaked_objects`, which names each surviving object        |
|  [15]   | `set[str]` iteration in a hosted workload              | Sorted keys, or `--python-use-system-env` with the pinned seed   |
|  [16]   | Profiler attached during a gated run                   | `-c profile`, which the gate never reads                         |

## [07]-[TARGETS]

Benchmarks the rebuild holds, each measuring one public operation of the module its file names, existing cases moving into them.

`libraries/data`, `rasm.records`:

| [INDEX] | [FILE]                    | [BENCHMARK]                                  | [MEASURES]                                      |
| :-----: | :------------------------ | :------------------------------------------- | :---------------------------------------------- |
|  [01]   | `bench_records_trees.py`  | `test_tree_diff[owners, edited]`             | `diff` of 100 and 10,000 owners, 1% and 25%     |
|  [02]   | `bench_records_trees.py`  | `test_tree_merge[owners, edited]`            | `merge` of those edits, equal to the edited one |
|  [03]   | `bench_records_trees.py`  | `test_tree_transfer`, `test_tree_revert`     | Reparametrization and its inverse               |
|  [04]   | `bench_records_trees.py`  | `test_reached[nodes, shape]`                 | Reachability over chain and fan-out graphs      |
|  [05]   | `bench_records_stores.py` | `test_record_file_written[records]`, `_read` | Atomic write through `os.replace`, decode       |
|  [06]   | `bench_records_stores.py` | `test_record_file_revised[records]`          | Read, change, and write cycle                   |
|  [07]   | `bench_records_stores.py` | `test_content_hash[records, keys]`           | Framed BLAKE2b, one digest across key orders    |
|  [08]   | `bench_records_fields.py` | `test_case_decoded[variants, text]`          | Tagged `Case` unions under `Meta` limits        |

`libraries/graphics`, `rasm.typography`:

| [INDEX] | [FILE]                         | [BENCHMARK]                                    | [MEASURES]                                    |
| :-----: | :----------------------------- | :--------------------------------------------- | :-------------------------------------------- |
|  [01]   | `bench_typography_runs.py`     | `test_binary_shaped[runs, script]`             | HarfBuzz shaping of 20 and 400 runs           |
|  [02]   | `bench_typography_runs.py`     | `test_binary_of[letters]`                      | Cold font parse into `Binary`                 |
|  [03]   | `bench_typography_runs.py`     | `test_binary_pieces[letters]`, `_drawn`        | Contours of glyphs and of a shaped run        |
|  [04]   | `bench_typography_nib.py`      | `test_outline_swept`, `test_outline_monoline`  | Nib sweep over glyph-sized skeletons          |
|  [05]   | `bench_typography_paths.py`    | `test_outline_union`, `test_outline_offset`    | Boolean and offset of overlapping contours    |
|  [06]   | `bench_typography_measure.py`  | `test_outline_moments`, `test_column_coverage` | Moments and coverage over a glyph set         |
|  [07]   | `bench_typography_coverage.py` | `test_coverage_uncovered[face]`                | Codepoint coverage of a face against a locale |
|  [08]   | `bench_typography_plans.py`    | `test_rules_planned[face]`                     | Anchor, join, and mark rule plan of a face    |
|  [09]   | `bench_typography_builds.py`   | `test_constructed[letters]`                    | Font construction to bytes, fresh cache       |

`libraries/runtime`, `rasm.cli` and `rasm.telemetry`:

| [INDEX] | [FILE]                       | [BENCHMARK]                                | [MEASURES]                                     |
| :-----: | :--------------------------- | :----------------------------------------- | :--------------------------------------------- |
|  [01]   | `bench_cli_invocations.py`   | `test_invoked[commands]`                   | Parse, dispatch, and exit of 1 and 256 calls   |
|  [02]   | `bench_cli_invocations.py`   | `test_invoked_cold`                        | Subprocess start to exit, `child_maxrss_bytes` |
|  [03]   | `bench_telemetry_entries.py` | `test_logger_disabled[calls]`              | Level check of a filtered `debug` call         |
|  [04]   | `bench_telemetry_entries.py` | `test_handler_formatted[records, nesting]` | JSON entries with `masked` and `correlated`    |
|  [05]   | `bench_telemetry_entries.py` | `test_relayed[lines]`                      | Child output relayed into a handler            |

`blender/libraries/imaging`, `rasm.imaging`, headless on 3.13:

| [INDEX] | [FILE]                         | [BENCHMARK]                                     | [MEASURES]                                  |
| :-----: | :----------------------------- | :---------------------------------------------- | :------------------------------------------ |
|  [01]   | `bench_imaging_comparison.py`  | `test_comparison_of[size]`, `_strided[size]`    | FLIP and SSIM, 128x96 to 3840x2160          |
|  [02]   | `bench_imaging_metering.py`    | `test_samples_of[size]`, `test_histogram_of`    | Display decode and plate statistics         |
|  [03]   | `bench_imaging_metering.py`    | `test_waveform[cells]`, `test_vectorscope_of`   | Scope rasters over a 3840x2160 plate        |
|  [04]   | `bench_imaging_lighting.py`    | `test_lighting_read[size]`                      | Mood and gel reading of a plate             |
|  [05]   | `bench_imaging_processors.py`  | `test_converted_image[size, cache]`             | OCIO conversion, processor cache cold, warm |
|  [06]   | `bench_imaging_film.py`        | `test_film_developed[size]`                     | Film response over a plate                  |
|  [07]   | `bench_imaging_luts.py`        | `test_lattice_samples[edge]`, `test_lut_read`   | Cube bake and read at edges 17, 33, 65      |
|  [08]   | `bench_imaging_calibration.py` | `test_chart_placement_aligned`                  | Homography fit and patch means              |
|  [09]   | `bench_imaging_panoramas.py`   | `test_to_image[projection, size]`, `_to_ray`    | Projections at 2048x1024 and 8192x4096      |
|  [10]   | `bench_imaging_frames.py`      | `test_homography`, `test_st_map_displaced`      | Warp sampling over a raster                 |
|  [11]   | `bench_imaging_lenses.py`      | `test_thin_lens_confusion[size]`, `test_kernel` | Circle of confusion and aperture kernel     |
|  [12]   | `bench_imaging_integration.py` | `test_population_integrated`, `test_discs`      | Sobol integration and disc population       |
|  [13]   | `bench_imaging_tiles.py`       | `test_gaussian_tile[side]`, `test_ranks`        | Tile synthesis and rank transform           |
|  [14]   | `bench_imaging_buffers.py`     | `test_resized[size, filter]`                    | OpenImageIO resize between plate sizes      |
|  [15]   | `bench_imaging_images.py`      | `test_image_written[codec, size]`, `_read`      | EXR per codec with `written_bytes`          |
|  [16]   | `bench_imaging_multilayer.py`  | `test_multilayer_read`, `test_fingerprint`      | Layered EXR read and content hash           |
|  [17]   | `bench_imaging_documents.py`   | `test_document_written[layers]`                 | Layered document write of 1 and 32 layers   |

`blender/libraries/rendering`, `rasm.rendering`, headless on 3.13:

| [INDEX] | [FILE]                          | [BENCHMARK]                                 | [MEASURES]                                |
| :-----: | :------------------------------ | :------------------------------------------ | :---------------------------------------- |
|  [01]   | `bench_rendering_queue.py`      | `test_render_queue_decoded[jobs]`, `_steps` | Queue codec and frame step expansion      |
|  [02]   | `bench_rendering_queue.py`      | `test_progress_forecast[jobs]`              | Remaining frames and forecast of one poll |
|  [03]   | `bench_rendering_solar.py`      | `test_sun_position_at[samples]`             | NREL SPA over 1,440 and 525,600 minutes   |
|  [04]   | `bench_rendering_solar.py`      | `test_solar_day_of`, `test_sun_paths_of`    | Daylight of one date, paths of a year     |
|  [05]   | `bench_rendering_references.py` | `test_reference_image_drawn[family, size]`  | Gel, dapple, and blinds reference rasters |

`blender/extension`, `rasm.blender` inside Blender:

| [INDEX] | [FILE]                          | [BENCHMARK]                                     | [MEASURES]                               |
| :-----: | :------------------------------ | :---------------------------------------------- | :--------------------------------------- |
|  [01]   | `bench_extension_nodes.py`      | `test_made[nodes, depth]`                       | Cold node group build, 25 and 400 nodes  |
|  [02]   | `bench_extension_nodes.py`      | `test_reconciled_unchanged`, `_reconciled`      | No-op and incremental reconciliation     |
|  [03]   | `bench_extension_snapshots.py`  | `test_snapshot_capture`, `_apply`, `_projected` | RNA snapshot of owners and its restore   |
|  [04]   | `bench_extension_evaluation.py` | `test_view_layer_update[objects]`               | Depsgraph evaluation of tagged objects   |
|  [05]   | `bench_extension_evaluation.py` | `test_instances[objects]`, `test_meshed_hit`    | Instance copies, mesh scope, raycasts    |
|  [06]   | `bench_extension_images.py`     | `test_pixels_read[size]`, `_written[size]`      | `foreach_get` and `foreach_set` transfer |
|  [07]   | `bench_extension_routing.py`    | `test_view_layer_routed[layers, passes]`        | Pass routing across view layers          |
|  [08]   | `bench_extension_undo.py`       | `test_undo_cycle`, `test_blend_saved`           | Memfile undo, save, and reload           |
|  [09]   | `bench_extension_compositor.py` | `test_layer_stack_read`, `_written`             | Stack service over 1 and 32 layers       |
|  [10]   | `bench_extension_canvas.py`     | `test_canvas_drawn[labels]`                     | Overlay draw per redraw in `-c viewport` |

`blender/darkroom`, Darkroom inside Blender:

| [INDEX] | [FILE]                         | [BENCHMARK]                            | [MEASURES]                                     |
| :-----: | :----------------------------- | :------------------------------------- | :--------------------------------------------- |
|  [01]   | `bench_darkroom_queue.py`      | `test_queue_pipeline[jobs]`            | Queue from submission to written frames        |
|  [02]   | `bench_darkroom_stacks.py`     | `test_layer_stacks_reconciled[layers]` | Stack edits reconciled into compositor trees   |
|  [03]   | `bench_darkroom_previews.py`   | `test_preview_tiles[tiles]`            | Preview tile batch through the sampler         |
|  [04]   | `bench_darkroom_capture.py`    | `test_cycles_capture[complexity]`      | Studio capture, `cycles_*` metrics in `-c gpu` |
|  [05]   | `bench_darkroom_eevee.py`      | `test_eevee_offscreen[frames]`         | Offscreen turntable render                     |
|  [06]   | `bench_darkroom_eevee.py`      | `test_eevee_viewport`                  | Viewport turntable in `-c viewport`            |
|  [07]   | `bench_darkroom_compositor.py` | `test_compositor_stacks[effects]`      | Catalog effects evaluated on a plate           |
|  [08]   | `bench_darkroom_temporal.py`   | `test_temporal_blend[frames]`          | Temporal host blend across frames              |

## [08]-[SOURCES]

Rasm:
- `products/developer/nx/python/executors/bench/executor.ts`, `products/developer/nx/python/plugin.ts`
- `products/developer/nx/blender/executors/test-host/{executor,decode}.ts`, `products/developer/nx/blender/plugin.ts`
- `products/developer/nx/vitest/executors/bench/{executor,rounds}.ts` for fresh-process rounds
- `libs/typescript/developer/nx/benchmark/{gate,policy,pytest,suite,sample,ratchet}.ts`
- `tests/support/python/testing/bench.py`, `tests/support/python/blender_host/{bootstrap,plugin,runner}.py`, `bench/`
- `flake.nix` `interpreters`, nixpkgs `pkgs/development/interpreters/python/cpython/default.nix`
- `.github/workflows/{ci,host-tests}.yml`, `.github/ci.jq`

Packages:
- `ionelmc/pytest-benchmark` `src/pytest_benchmark/{plugin,fixture,session,stats}.py`
- `bloomberg/pytest-memray` `src/pytest_memray/{plugin,marks}.py`, `bloomberg/memray`
- `psf/pyperf` `pyperf/{_runner,_utils,_compare}.py`
- `airspeed-velocity/asv` `asv/_stats.py`, `asv/step_detect.py`
- `CodSpeedHQ/pytest-codspeed` `src/pytest_codspeed/plugin.py`
- CPython 3.15 `Lib/profiling/sampling/`, What's New in Python 3.15 (JIT, PEP 799, PEP 810, GC), `benfred/py-spy`

Projects:
- `python/pyperformance` `pyperformance/data-files/benchmarks/bm_*/run_benchmark.py`, `MANIFEST`, `pyperformance/compare.py`
- `numpy/numpy` `benchmarks/benchmarks/common.py`, `bench_*.py`, `.spin/cmds.py`
- `pandas-dev/pandas` `asv_bench/benchmarks/pandas_vb_common.py`, `pixi.toml` task `ci-asv`
- `scikit-learn/scikit-learn` `asv_benchmarks/benchmarks/{common,datasets}.py`
- `pydantic/pydantic` `tests/benchmarks/test_north_star.py`, `.github/workflows/codspeed.yml`
- `pola-rs/polars` `py-polars/tests/benchmark/`, `.github/workflows/benchmark-remote.yml`
- `jcrist/msgspec` `benchmarks/`, `tests/prof/perf/`, `.github/workflows/codspeed.yml`
- `blender/blender` `tests/performance/api/{environment,test}.py`, `tests/performance/tests/{geometry_nodes,cycles}.py`
