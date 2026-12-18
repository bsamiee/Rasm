# [RUST_BENCHMARKS]

Rust suites under `tests/benchmarks/rust/` hand one list of cases to every profile of harness `rasm-bench`. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names.

## [01]-[PACKAGES]

| [INDEX] | [PROFILE]      | [PACKAGE]          | [METRICS]                                                                      |
| :-----: | :------------- | :----------------- | :----------------------------------------------------------------------------- |
|  [01]   | `timing`       | `criterion`        | `wall_ns`                                                                      |
|  [02]   | `alloc`        | Counting allocator | `alloc_count`, `alloc_bytes`, `realloc_count`, `peak_bytes`, `live_bytes`      |
|  [03]   | `counters`     | Kernel counters    | `instructions`, `cycles`, `energy_nj` (macOS), `cache_misses`, `branch_misses` |
|  [04]   | `instructions` | `gungraun`         | `instructions` under Callgrind, outside macOS                                  |
|  [05]   | `paired`       | `tango-bench`      | `wall_ns` pairs                                                                |

Rejected packages:

| [INDEX] | [PACKAGE]                   | [REASON]                                                      |
| :-----: | :-------------------------- | :------------------------------------------------------------ |
|  [01]   | `divan`                     | No machine-readable output                                    |
|  [02]   | `codspeed-*-compat`         | Older Criterion, with verdicts in its vendor's service        |
|  [03]   | `iai`, `iai-callgrind`      | Superseded by `gungraun`                                      |
|  [04]   | `dhat`                      | Global lock and backtrace per allocation                      |
|  [05]   | `darwin-kperf`              | Private framework needing root                                |
|  [06]   | `stats_alloc`, `peak_alloc` | Peak or counts missing                                        |
|  [07]   | Tool baselines              | `--save-baseline` of Criterion and `gungraun`, a second store |

## [02]-[LAYOUT]

```text
tests/benchmarks/rust/<category>/
  Cargo.toml            # rasm-bench-<category>, one [[bench]] per profile, harness = false
  <profile>.rs          # mod workloads, one driver call
  workloads.rs          # cases() chaining every crate module
  workloads/<crate>.rs  # cases of one library crate
  fixtures/             # public files a format reads
tests/support/rust/bench/  # rasm-bench: cases, drivers, allocator, counters, reports
```

- `[[bench]]` names select their profile, and any other name runs as `timing`
- Products (`derang`, `muxer`) join the category of the library they drive through artifact dependencies, with `metadata.nx.host` set
- Case ids take `<operation>/<regime>/<size>` in lowercase words joined by `-` (`mesh-boolean/coplanar/49152-triangles`)
- Every profile reports the same id, and drivers refuse a repeated one

## [03]-[CASES]

`Case` constructors take input points, a label, `input`, `run`, and `check`, named for what `run` does to its input:

| [INDEX] | [CONSTRUCTOR]                                    | [MEASURES]                                             |
| :-----: | :----------------------------------------------- | :----------------------------------------------------- |
|  [01]   | `new`                                            | Call reading a shared input                            |
|  [02]   | `mutating`, `stateful`                           | Call changing a fresh copy, or state kept across calls |
|  [03]   | `per_call`, `consumed_per_call`, `warm_per_call` | Call needing new state each time                       |
|  [04]   | `awaited`, `awaited_per_call`                    | Future on a runtime                                    |

- `check` digests output facts or returns `Refused`, before and after each series
- `allocating` states what `alloc` accepts (`Zero`, `Bounded`, `Balanced`, `Retaining`), `Balanced` by default
- `Reallocation::Moving` counts growth as allocate, copy, and free
- `pooled` marks parallel cases, which gate allocations as sampled counts and skip the 98% performance core floor
- `concurrent` sends a single-threaded, compute-bound case through Tango, and every other case alternates processes
- Seeded inputs use `ChaCha8Rng`, as `StdRng` can change its stream in any `rand` release

## [04]-[RUNS]

`@rasm/nx-rust` infers `bench` for packages holding a profile, each profile a configuration:
- Default runs gate `alloc` on every OS, with `counters` on macOS and `instructions` on Linux, and `-c update` records the same profiles
- `-c alloc`, `-c counters`, and `-c instructions` gate one profile, and `-c update-<profile>` records its baseline
- `-c timing` measures `wall_ns` ungated, the default of packages without a count profile
- `paired` runs Tango where a `paired` target exists, else alternating Criterion processes
- `instructions` need Valgrind and `gungraun-runner` at the version `Cargo.lock` holds, both in the default shell on Linux
- `counters` need a host with hardware counters, with `kernel.perf_event_paranoid` at 2 or below on Linux
