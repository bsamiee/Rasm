# [RUST_BENCHMARKS]

Benchmark packages under `tests/benchmarks/rust/`: tools, layout, workload rules, measurements, Nx and ledger integration, and the cases each library owes.

## [01]-[PACKAGES]

Each profile takes one package, chosen by the raw samples it exports to the ledger:

| [INDEX] | [PACKAGE]             | [PROFILE]      | [REASON]                                                                 |
| :-----: | :-------------------- | :------------- | :----------------------------------------------------------------------- |
|  [01]   | `criterion`           | `timing`       | Per-sample `iters` and `times` export, groups, `Throughput`, `--test`    |
|  [02]   | `tango-bench`         | `paired`       | Baseline and candidate processes in lockstep, per-pair CSV dump          |
|  [03]   | `gungraun`            | `instructions` | Callgrind counts, deterministic per input, JSON summary                  |
|  [04]   | `rasm-bench` alloc    | `alloc`        | Zero-allocation and bounded gates, moving realloc, sharded counters      |
|  [05]   | `rasm-bench` counters | `counters`     | `proc_pid_rusage` on macOS, `perf_event_open` on Linux, one report shape |
|  [06]   | `rand` `ChaCha8Rng`   | Fixtures       | Seeded stream stable across `rand` releases                              |
|  [07]   | `xxhash-rust` XXH3    | Oracles        | Digest of the output facts an oracle compares                            |

Package facts the profiles rely on:
- `criterion` 0.8 drops async-std, adds `Throughput::ElementsAndBytes`, and shifts the stack per sample through `alloca`
- `criterion` defaults hold 100 samples, 3 s warm-up, 5 s measurement, and `SamplingMode::Auto`, which turns `Flat` for long cases
- `criterion` `--test` runs each routine once, and `sampling_mode` exists on `BenchmarkGroup` alone
- `criterion` 0.9 sits unreleased with `BatchSize` made `#[non_exhaustive]`, so drivers match it with a wildcard arm
- `tango-bench` 0.9 runs candidate and baseline as child processes over a shared-memory lockstep page
- `tango-bench` `--dump` writes headerless `baseline_total, candidate_total, iterations` rows, one file per case
- `tango-bench` marks a change at `|z| >= 2.6` beyond `--noise-threshold` (default 1%), and `hw-timer` reads `rdtscp` on x86-64 alone
- `gungraun` 0.20 (renamed from `iai-callgrind` at 0.17) runs Callgrind, Cachegrind, DHAT, and Linux `perf` as tools
- `gungraun` writes summary schema v7 through `--save-summary=json`, each case's count at `profiles[].data.total.metrics.Ir.values.new`
- `gungraun-runner` matches the library version exactly, and `#[benches::<id>(iter = ..)]` generates cases from an iterator
- `gungraun` test mode runs each case once without Valgrind, the one form it takes on macOS

Rejected packages:

| [INDEX] | [PACKAGE]                   | [REASON]                                                            |
| :-----: | :-------------------------- | :------------------------------------------------------------------ |
|  [01]   | `divan`                     | No machine-readable output, releases stopped at 0.1.21              |
|  [02]   | `codspeed-*-compat`         | Baselines and verdicts in CodSpeed's service, compat layer pre-0.8  |
|  [03]   | `iai`, `iai-callgrind`      | Superseded by `gungraun`                                            |
|  [04]   | `dhat`                      | Global lock and backtrace per allocation, same series as `alloc`    |
|  [05]   | `darwin-kperf`              | Calling thread alone, root or private entitlement, no ABI guarantee |
|  [06]   | `stats_alloc`, `peak_alloc` | No peak or no counts, and no gate                                   |
|  [07]   | `#[bench]`, `bencher`       | Nightly libtest harness with no statistics or export                |
|  [08]   | `hyperfine`                 | Whole-process timing, spawn cost inside every sample                |
|  [09]   | `cargo-criterion`           | No release since 2021, JSON output breaks midway                    |
|  [10]   | Tool baselines              | Criterion and `gungraun` `--save-baseline` form a second store      |

## [02]-[LAYOUT]

Each library category holds one benchmark package, `rasm-bench-<category>`, and each library crate one workload module in it:

```text
tests/benchmarks/rust/<category>/
  Cargo.toml            rasm-bench-<category>, one [[bench]] per profile, harness = false
  README.md             cases, sizes, oracles, and what each profile excludes
  timing.rs             Criterion wall time
  alloc.rs              counting allocator
  counters.rs           hardware counters
  paired.rs             Tango lockstep A/B
  instructions.rs       Callgrind counts through gungraun
  workloads.rs          cases() over every crate module
  workloads/<crate>.rs  cases of one library crate
  fixtures/             public corpora a format reads
tests/support/rust/bench/
  case.rs               Case, Id, Size, Allocation
  timing.rs, alloc.rs, counters.rs, paired.rs, instructions.rs
  allocation.rs, rusage.rs, perf.rs, report.rs
```

Layout rules:
- Profile roots take the profile name, as `@rasm/nx-rust` reads the profile from the target name
- Roots hold `mod workloads;` and one driver call, as a global allocator binds per binary
- Packages hold one root per profile, and a filter selects a crate (`nx bench rasm-bench-geometry -- mesh-boolean/`)
- Workload modules take the module name of the crate they measure (`workloads/mesh.rs` for `rasm-mesh`)
- `rasm-bench` holds the case model, drivers, fixtures, and exports, so a package holds workloads alone
- Products (`derang`, `muxer`) join the category of the library they drive, with `metadata.host` when they spawn a host process
- Fixture binaries a case spawns take the subject they stand in for (`echo-peer`, `tui-peer`)

Case ids are Criterion full ids, `<operation>/<regime>/<size>`, and every profile reports the same id so the ledger pairs them:
- `<operation>` names the library operation in its field's term (`mesh-boolean`, `bvh-build`, `fft`), never the crate alone
- `<regime>` names the input distribution that changes the algorithm's path (`coplanar`, `power-law`, `stiff`), or `default`
- `<size>` holds a count and its unit (`50000-triangles`, `1MiB`, `64-clients`), so a ledger row states its scale
- Ids hold lowercase words joined by `-` and segments joined by `/`, as Criterion writes each segment as a folder
- Drivers refuse a repeated id before measuring, as Criterion accepts one and merges both histories under it

Benchmark members take one spelling across packages, under the RFC 430 forms of `docs/Naming.md`:

| [INDEX] | [MEMBER]        | [NAME]                                     | [HOLDS]                                   |
| :-----: | :-------------- | :----------------------------------------- | :---------------------------------------- |
|  [01]   | Case list       | `fn cases() -> impl Iterator<Item = Case>` | Every case of one crate module            |
|  [02]   | Fixture         | `input`                                    | Closure building the input                |
|  [03]   | Measured call   | `run`                                      | One public library operation              |
|  [04]   | Oracle          | `check`                                    | Digest of output facts, or a refusal      |
|  [05]   | Size axis       | `const SIZES: [_; N]`                      | Sizes of one operation, smallest first    |
|  [06]   | Regime axis     | Fieldless enum, `IntoStaticStr`            | Input distributions in `strum` kebab case |
|  [07]   | Allocation rule | `Allocation::{Zero, Bounded(n), Balanced}` | Gate `alloc` applies to the case          |

## [03]-[WORKLOADS]

Cases measure one public library operation over inputs the product meets, at sizes that show its growth:
- Inputs take the product's shapes: spheres, extruded profiles with holes, façade grids, power-law graphs, stiff ODEs
- Formats with public samples (DWG, IFC, BCF, PDF, XLSX) read corpora from `fixtures/`, as generators miss what exporters write
- Generated inputs seed `rand::rngs::ChaCha8Rng` (feature `chacha`), as `StdRng` may change its stream in any `rand` release
- Sizes differ by 100x or more, the largest past the last-level cache, so the ledger shows growth and the cache cliff
- Regimes pair a typical input with the input that takes the slow path (coplanar CSG, near-collinear cleanup, prime-length FFT)
- Oracles hold an analytic value, an invariant (Euler characteristic, Parseval energy), or a reference (`petgraph::algo::dijkstra`)
- `check` runs before and after the measured series, so a wrong result never records a time

Measured regions hold the operation alone:
- Fixture construction, oracle digests, and output inspection run in `input` and `check`, outside every measurement
- `iter_batched(.., BatchSize::LargeInput)` drops megabyte outputs after the timer, as `iter_with_large_drop` holds `SmallInput` batches
- `iter` keeps drop inside timing when the caller pays it on the same path (a parsed tree dropped at scope end)
- Inputs a call mutates take `iter_batched_ref`, which drops input and output after the timer, and `iter_batched` times a moved input's drop
- `BatchSize::PerIteration` stays for inputs holding a resource (a socket, a child), as it costs 350 ns of overhead per call
- Servers, runtimes, listeners, and children start once in `input`, and a session case measures requests over warm connections
- `core::hint::black_box` wraps the input at the call and the output, so no constant folds and no unread result drops
- Lazy outputs (iterators, streams) drain inside `run`, as a returned adapter measures its construction alone
- Per-query operations (one ray, one key event) run over a batch of distinct inputs, as one repeated input trains the predictor

Statistical validity comes from the sampler, never from fewer samples:
- Criterion keeps its defaults, and a long case raises `measurement_time` on its group in place of `sample_size(10)`
- `SamplingMode::Auto` switches a case to `Flat` once a linear sweep would take twice the target time
- Paired runs alternate baseline and candidate per sample, so drift during the run cancels inside each pair
- Callgrind counts repeat exactly for single-threaded code and take one sample

Noise sources and their control:

| [INDEX] | [SOURCE]                  | [HOST]        | [CONTROL]                                                  |
| :-----: | :------------------------ | :------------ | :--------------------------------------------------------- |
|  [01]   | P-core and E-core placing | Apple Silicon | `request_interactive_qos`, a `p_core_ratio` floor of 0.95  |
|  [02]   | Thermal and power state   | Apple Silicon | Mains power, `caffeinate`, one benchmark process at a time |
|  [03]   | Shared virtual CPUs       | Linux CI      | Callgrind counts gate, wall time stays a record            |
|  [04]   | Frequency scaling         | Linux         | `performance` governor and turbo off on owned hosts        |
|  [05]   | Code and stack placement  | Both          | Criterion and Tango `alloca` shifts, a size axis per case  |
|  [06]   | Rayon pool startup        | Both          | `rayon::broadcast` before the first measurement            |
|  [07]   | Allocator state           | Both          | Warm-up before sampling, the allocator the product links   |
|  [08]   | Parallel Nx tasks         | Both          | Bench targets set `parallelism: false`                     |

## [04]-[MEASUREMENTS]

Each profile measures one quantity family over the same cases:

| [INDEX] | [PROFILE]      | [SOURCE]                           | [METRICS]                                                                 |
| :-----: | :------------- | :--------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | `timing`       | Criterion wall clock               | `time`                                                                    |
|  [02]   | `alloc`        | `CountingAlloc` global allocator   | `alloc_count`, `alloc_bytes`, `realloc_count`, `peak_bytes`, `curr_bytes` |
|  [03]   | `counters`     | `proc_pid_rusage` `RUSAGE_INFO_V6` | `instructions`, `cycles`, `p_instructions`, `p_cycles`, `energy_nj`       |
|  [04]   | `counters`     | `perf_event_open` group, Linux     | `instructions`, `cycles`, `cache_misses`, `branch_misses`                 |
|  [05]   | `instructions` | Callgrind under `gungraun`, Linux  | `instructions`, cache events on request                                   |
|  [06]   | `paired`       | Tango lockstep A/B                 | `time` of baseline and candidate per pair                                 |

Allocation rules:
- `Reallocation::Moving` counts each growth as allocate, copy, and free, and `InPlace` measures the system allocator's realloc
- `Allocation::Zero` refuses any allocation, `Bounded(n)` more than `n` blocks, and `Balanced` retained bytes alone
- Rayon pools start through `rayon::broadcast` before the first scope, so worker stacks never count against a case
- Counts cover every thread of the process, so a case joins its workers before its scope ends
- `peak_bytes` is the heap high-water mark above the scope's entry, never resident memory
- Shards index by `thread::current_id()` inside `CachePadded` cells, as a hash of a thread-local address puts Linux threads on one shard

Counter rules:
- `proc_pid_rusage` counts cover all threads, and `RUSAGE_INFO_V6` adds P-core counts (`ri_pinstructions`, `ri_pcycles`) and `ri_energy_nj`
- `p_core_ratio` is `p_cycles / cycles`, and a sample below 0.95 refuses the run, as E-core cycles change the rate a comparison reads
- `libc` and `libproc` stop at `rusage_info_v4`, so `rasm-bench` declares `rusage_info_v6` from the SDK's `sys/resource.h`
- Resident peaks (`ri_lifetime_max_phys_footprint`, `ru_maxrss`) only rise within a process, so a case's peak is `alloc` `peak_bytes`
- Linux reads user-space counts as one `perf-event2` group over one interval, and a host without a PMU refuses the profile
- Callgrind serializes threads and simulates the CPU, so its counts compare across runners and its wall time measures nothing
- `instructions` builds under `[profile.bench]` with `debug = true`, as `gungraun` resolves its entry point by symbol
- Cache and branch events join a case whose change targets layout or branching (bit masks, sorted batches, column layout)

Rust libraries hold no GPU work, and Metal timing belongs to the Swift and C++ suites. I/O cases set `Throughput::Bytes`, write under `CARGO_TARGET_TMPDIR`, and state whether a read hits page cache, as every run after the first does.

## [05]-[INTEGRATION]

`@rasm/nx-rust` infers one `bench` target per package, executor `@rasm/nx-rust:bench`, with `cache: false` and `parallelism: false`:

| [INDEX] | [CONFIGURATION]     | [RUNS]                                                    | [RECORDS]                                 |
| :-----: | :------------------ | :-------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Default, `timing`   | `cargo bench --locked --package <package> --bench timing` | Gated comparison, ledger rows             |
|  [02]   | `alloc`, `counters` | Native profile binary with `RASM_BENCH_OUTPUT` set        | Gated comparison, ledger rows             |
|  [03]   | `instructions`      | `gungraun` binary with `--save-summary=json`              | Gated comparison, ledger rows             |
|  [04]   | `paired`            | Tango `compare` of candidate against baseline binary      | Ledger rows                               |
|  [05]   | `paired-baseline`   | Paired binary built from a clean committed tree           | Binary under `paired-baselines/<commit>/` |
|  [06]   | `smoke`             | `cargo bench -- --test`, each case once with its oracle   | Nothing                                   |
|  [07]   | `update-<profile>`  | Profile run accepted as baseline after ratchet checks     | Baseline                                  |

Raw samples reach the ledger through one reader per tool:
- `Reports.criterion` divides each `new/sample.json` `times` entry by its `iters` entry, named by `benchmark.json` `full_id`
- `Reports.native` decodes the JSON rows (`name`, `digest`, one array per metric) a native profile writes to `RASM_BENCH_OUTPUT`
- `Paired.run` splits each Tango CSV row into baseline and candidate nanoseconds per iteration
- Each run becomes a `Suite` (`ecosystem: rust`, `suite: <project>-<target>`) written as `suite.json` beside its raw files
- `BenchGate` compares it with the baseline and appends one row per metric to `tests/benchmarks/ledger/decision.tsv`
- Ledger rows hold `suite`, `benchmark`, `metric`, `baseline` and `candidate` medians, `delta_pct`, `p_value`, and `decision`
- `decision` is `keep`, `revert`, or `unchanged`, and `notes` holds the regression reason beside `timestamp`, `commit`, and `variable`

`Policy` applies each metric's budget, with Rust executor defaults `alpha: 0.01`, `minDeltaRatio: 0.05`, `instructionMinDeltaRatio: 0.01`, `noiseFloorNs: 1`, and `tailRatio: 0.1`:

| [INDEX] | [METRIC]                                                    | [BUDGET]         | [REGRESSION]                                     |
| :-----: | :---------------------------------------------------------- | :--------------- | :----------------------------------------------- |
|  [01]   | `time`                                                      | `latency`        | Rank test below `alpha` with a 5% and 1 ns shift |
|  [02]   | `time` P90                                                  | `latency`        | Tail past 10% with a bootstrap bound above zero  |
|  [03]   | `instructions`                                              | `instructions`   | Shift of 1%, one sample deciding                 |
|  [04]   | `alloc_count`, `alloc_bytes`, `peak_bytes`, `realloc_count` | `ceiling`        | Rise past the baseline median and tolerance      |
|  [05]   | `curr_bytes`, `live_bytes`                                  | `zero-tolerance` | Any retained byte                                |
|  [06]   | `cycles`, `p_instructions`, `p_cycles`, `energy_nj`         | `latency`        | Same test as `time`                              |

Benjamini-Hochberg adjustment applies once a suite holds 10 timed metrics, and a round bootstrap replaces the rank test when samples arrive in rounds.

Changes `@rasm/nx-rust` and `@rasm/nx` take for these rules:
- `BenchProfile` gains `instructions` read from the `gungraun` summary, and loses `heap`
- `NativeMetrics.counters` gives `cycles` and the `RUSAGE_INFO_V6` series the `latency` budget, as `ceiling` with zero tolerance fails on noise
- `resident_size` and `phys_footprint` leave the counter report
- Paired samples take a paired test (Wilcoxon signed-rank on pair differences), as a test over pooled sets discards the pairing
- Tango's `--fail-fast` exit stops failing the task, so `Policy` alone decides a paired verdict
- `tango-bench` drops `hw-timer`, as it reads x86-64 TSC ticks as nanoseconds and does nothing on arm64
- Ledger rows reference the `suite.json` files they decided on, as the ledger is the one baseline store and a median feeds no rank test

CI lanes and hosts:
- Rust test lane on Linux runs `bench -c smoke` on affected packages, so every case compiles and passes its oracle
- Rust test lane on Linux runs `bench -c instructions` on affected packages, as CI virtual machines can lack counters and share cores
- Self-hosted macOS arm64 runner (`[self-hosted, macOS, ARM64]`) runs `timing`, `alloc`, `counters`, and `paired` on `main`
- Pull requests changing a library run `paired` against the merge base on that runner, the one timing comparison free of drift
- Packages with `metadata.host` (tag `bench:host`) run in the host-tests workflow on their host
- Hosted-runner wall time never gates, as a neighbor's load moves it past `minDeltaRatio`

## [06]-[PATTERNS]

`rasm-bench` owns the case model, so a workload module states fixture, call, and oracle once and every profile reads it:

```rust
pub struct Case {
    pub id: Id,
    pub throughput: Throughput,
    pub allocation: Allocation = Allocation::Balanced,
    prepare: Box<dyn Fn() -> Prepared>,
}
impl Case {
    pub fn new<I: 'static, O: 'static>(
        run: fn(&I) -> O,
        check: impl Fn(&I, &O) -> Result<u64, Refused> + 'static,
        id: Id,
        throughput: Throughput,
        input: impl Fn() -> I + 'static,
    ) -> Self { .. }
}
```

`Prepared` holds the built input, the digest `check` returned on a first run, and the erased call, and `Refused` names the oracle's failed fact.

Workload modules cross their axes in one expression and name each regime by a fieldless enum:

```rust
const DIVISIONS: [u16; 2] = [9, 64];

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Placement { Overlap, Coplanar, Sliver }

pub fn cases() -> impl Iterator<Item = Case> {
    iproduct!(Placement::VARIANTS, DIVISIONS).map(|(&placement, divisions)| {
        let triangles = 12 * u64::from(divisions).pow(2);
        Case::new(
            |csg: &Csg| boolean(black_box(csg), None, None),
            move |_, solid| placement.watertight(solid),
            Id::new("mesh-boolean", placement, Size::new(triangles, "triangles")),
            Throughput::Elements(triangles),
            move || placement.csg(divisions),
        )
    })
}
```

`Placement::csg` builds a pair of refined boxes at the regime's offset, and `Placement::watertight` checks analytic volume, area, and Euler characteristic.

Drivers build each fixture lazily, as Criterion calls the routine closure once per sample and skips filtered cases:

```rust
pub fn timing(cases: impl IntoIterator<Item = Case>) {
    let mut criterion = Criterion::default().configure_from_args();
    cases.into_iter().for_each(|case| {
        let prepared = LazyCell::new(|| case.prepared());
        criterion
            .benchmark_group(case.id.operation)
            .throughput(case.throughput)
            .bench_function(BenchmarkId::new(case.id.regime, &case.id.size), |bencher| {
                bencher.iter_batched(|| (), |()| prepared.run(), BatchSize::LargeInput)
            });
        must(LazyCell::get(&prepared).map(Prepared::recheck).transpose());
    });
    criterion.final_summary();
}
```

Profile roots bind their allocator and call one driver:

```rust
#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

mod workloads;

fn main() -> Result<(), Report<BenchError>> { Ok(rasm_bench::alloc(&ALLOCATOR, &NativeOptions::parse(), workloads::cases())?) }
```

Anti-patterns and their rebuild:

| [INDEX] | [ANTI_PATTERN]                                       | [REBUILD]                                            |
| :-----: | :--------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | One size per operation (`mesh/qem/50000-to-5000`)    | `SIZES` axis spanning 100x or more                   |
|  [02]   | Case over a getter, constructor, or newtype          | Case of the operation calling it                     |
|  [03]   | Runtime, listener, or child built per iteration      | Built once in `input`, requests measured             |
|  [04]   | Input clone inside the timed closure                 | `iter_batched_ref` over the built input              |
|  [05]   | `iter_batched(\|\| (), .., BatchSize::PerIteration)` | `BatchSize::LargeInput`, or `iter` when drop is paid |
|  [06]   | `sample_size(10)` to shorten a run                   | Defaults, longer `measurement_time` for long cases   |
|  [07]   | Digest or assertion inside the timed closure         | `check` before and after the series                  |
|  [08]   | Returned iterator or stream left undrained           | Drained inside `run`                                 |
|  [09]   | Constant input read directly by the call             | `black_box(&input)` at the call                      |
|  [10]   | One input repeated by a hand loop inside `iter`      | Batch of distinct inputs, `Throughput::Elements(n)`  |
|  [11]   | Runner, `Case`, `Regime`, and `visit` per package    | `rasm-bench` case model and drivers                  |
|  [12]   | `StdRng` or a crate-local seeded wrapper             | `ChaCha8Rng::seed_from_u64`                          |
|  [13]   | DHAT `heap` profile beside `alloc`                   | `alloc` alone                                        |
|  [14]   | Case timing a dependency alone (`ratatui-*diff`)     | Case of the library code calling it                  |
|  [15]   | Fused operations under one id                        | One id per public operation                          |
|  [16]   | `#[inline]` or `#[cold]` with no measured effect     | Hint removed, or kept beside the `paired` case       |

## [07]-[TARGETS]

Each row is one case family of `workloads/<crate>.rs`, its id `<operation>/<regime>` and each size its last segment, and every family runs in `timing`, `alloc`, and `counters`. Symbols name the current public item, and the operation names the concept when the library rebuild renames it.

Rules from reading every package against its library:
- Setup per iteration moves into `input`: `network` `session/*`, `ai` `mcp/*`, `derang/*`, `muxer/*`, `terminal` `console/run-csv/*`
- Setup per iteration moves into `input`: `terminal` `session-dispatch/*`, `runtime` `batched-otlp-protobuf/*`
- Input clones leave the timed closure: `drawing` `hlr/*`, `cleanup/*`, `graphs` `layout/*`, `geospatial` `wgs84-utm/*`
- Input clones leave the timed closure: `interchange` `ifcx/incremental-edit/*`
- Fused cases split: spline fit and evaluate, kriging fit and predict, `set_fields` and `save`, DWG `layers` and `pages`, IFCX read and compose
- Cases timing their own code (`composed-overlap-add`, `tdigest` shard merge, `ipc-dictionary-group-by`, `local-enu`) measure the library call
- Cases timing a dependency alone (`ratatui-*diff`, `utci-pmv`) go, as the dependency's suite owns them
- Product operations (`derang`, `muxer`) reach their case through the product's library target, never an item made `pub` for it

### [07.1]-[AI]

| [INDEX] | [SYMBOL]                              | [ID]                         | [SIZES]               | [ORACLE]                             |
| :-----: | :------------------------------------ | :--------------------------- | :-------------------- | :----------------------------------- |
|  [01]   | `mcp` `Report::into_call_tool_result` | `report-layout/default`      | 100 / 10,000 rows     | Within budget, prefix, rest count    |
|  [02]   | `mcp` `Resources::resolve`            | `resource-resolve/templated` | 1,000 / 100,000 reads | Parameters equal template values     |
|  [03]   | `mcp` `Router::paginate`              | `list-page/default`          | 1,000 / 100,000 items | Pages concatenate to the sorted list |
|  [04]   | `mcp` `Handles::{hold,get,close}`     | `handle-churn/default`       | 1,000 / 100,000 calls | Value after hold, expiry after idle  |
|  [05]   | `mcp` routed hub over HTTP/2          | `session/tools-call`         | 1 / 64 clients        | Echoed bytes and request ids         |
|  [06]   | `derang` `dap::Framing`               | `dap-framing/{whole,split}`  | 1 KiB / 1 MiB         | Round trip at every split point      |
|  [07]   | `derang` `Output::{record,flush}`     | `output-buffer/ansi`         | 1,000 / 100,000 lines | Stripped lines, last 4,000 kept      |
|  [08]   | `muxer` `relay::{forward,rounds}`     | `relay/{1,16}-upstreams`     | 1,000 / 10,000 calls  | Tagged upstream per answer           |

### [07.2]-[DATA]

| [INDEX] | [SYMBOL]                  | [ID]                          | [SIZES]                  | [ORACLE]                    |
| :-----: | :------------------------ | :---------------------------- | :----------------------- | :-------------------------- |
|  [01]   | `arrow` `storage::write`  | `parquet-write/{flat,nested}` | 100,000 / 5,000,000 rows | Row count, read-back digest |
|  [02]   | `arrow` `storage::read`   | `parquet-scan/{flat,nested}`  | 100,000 / 5,000,000 rows | Generator digest            |
|  [03]   | `arrow` `storage::lookup` | `parquet-lookup/uuid-keys`    | 1,000 / 100,000 keys     | Exactly the matching rows   |
|  [04]   | `arrow` `decode`          | `batch-decode/{flat,list}`    | 100,000 / 5,000,000 rows | Generator digest            |

### [07.3]-[DOCUMENTS]

| [INDEX] | [SYMBOL]                            | [ID]                                | [SIZES]                | [ORACLE]                         |
| :-----: | :---------------------------------- | :---------------------------------- | :--------------------- | :------------------------------- |
|  [01]   | `pdf` `author`                      | `pdf-author/{linework,glyphs}`      | 10 / 200 pages         | Page count, fill probes          |
|  [02]   | `pdf` `proofs::render`              | `pdf-render/{vector,glyphs}`        | 72 / 300 dpi           | Pixel size, color probes         |
|  [03]   | `pdf` `extraction::paths`           | `pdf-paths/rectangles`              | 1,000 / 50,000 paths   | Rectangle count and areas        |
|  [04]   | `pdf` `extract`                     | `pdf-text/spans`                    | 10 / 200 pages         | Text digest                      |
|  [05]   | `pdf` `assemble`, `overlay`, `save` | `pdf-edit/{assemble,overlay,save}`  | 10 / 200 pages         | Page order, reachable objects    |
|  [06]   | `typst` `compile`                   | `typst-compile/{cold,warm}`         | 4 / 40 pages           | Page count, section metadata     |
|  [07]   | `typst` `compile_records`           | `typst-records/default`             | 16 / 1,024 records     | Each page's metadata, its record |
|  [08]   | `typst` `export::paged`             | `typst-export/{pdf,png,svg}`        | 4 / 40 pages           | Rerun with prior writes nothing  |
|  [09]   | `typst` `diagrams::compile`         | `typst-diagrams/mermaid`            | 4 / 64 diagrams        | Every block id within 2 passes   |
|  [10]   | `workbooks` `recalculate`           | `workbook-recalculate/{sum,lookup}` | 10,000 / 200,000 cells | Independent schedule             |
|  [11]   | `workbooks` `writing::block`        | `workbook-write/{float,mixed}`      | 10,000 / 200,000 cells | Calamine read-back digest        |
|  [12]   | `workbooks` `reading::records`      | `workbook-records/{float,mixed}`    | 10,000 / 200,000 cells | Records equal generated ones     |
|  [13]   | `workbooks` `templates::fill`       | `workbook-fill/styled`              | 1,000 / 50,000 cells   | Filled values and styles         |

### [07.4]-[DRAWING]

| [INDEX] | [SYMBOL]                              | [ID]                                 | [SIZES]                   | [ORACLE]                      |
| :-----: | :------------------------------------ | :----------------------------------- | :------------------------ | :---------------------------- |
|  [01]   | `drawing` `cleanup::coincident`       | `coincident/{exact,near-collinear}`  | 2,000 / 50,000 segments   | Unique spans, duplicates gone |
|  [02]   | `drawing` `cleanup::chain`            | `chain/{exact,micro-gap}`            | 2,000 / 50,000 segments   | Ring count and perimeter      |
|  [03]   | `drawing` `cleanup::clip`             | `clip/concave`                       | 1,000 / 50,000 strokes    | Analytic chord length         |
|  [04]   | `drawing` `hatches::expand`           | `hatch/concave`                      | 50 / 1,250 rooms          | Segment count and length      |
|  [05]   | `drawing` `regions::{boolean,offset}` | `region-{boolean,offset}/rooms`      | 50 / 1,250 rooms          | Inclusion-exclusion of areas  |
|  [06]   | `drawing` `strokes::{outline,dash}`   | `stroke-outline/{miter,round}`       | 1,000 / 50,000 segments   | Area of a straight stroke     |
|  [07]   | `drawing-views` `View::new`           | `hidden-line/{facade,solids}`        | 5,000 / 80,000 edges      | Analytic visible edges        |
|  [08]   | `drawing-views` `faces::faces`        | `visible-faces/facade`               | 5,000 / 80,000 edges      | Areas sum to the silhouette   |
|  [09]   | `drawing-views` `shadows`, `sections` | `{shadows,sections}/brise-soleil`    | 50 / 500 bays             | Shadow and cut lengths        |
|  [10]   | `drafting` `Typesetter::typeset`      | `typeset/{latin,mixed-script}`       | 100 / 10,000 runs         | Glyph count, advance width    |
|  [11]   | `drafting` `Typesetter::shape`        | `glyph-outline/{latin,mixed-script}` | 100 / 10,000 runs         | Outline area within bounds    |
|  [12]   | `drafting` `draw`                     | `annotation/{spacious,tight}`        | 50 / 2,000 items          | Labels equal measures         |
|  [13]   | `drafting` `notation` renderers       | `notation/{decimal,linear,bearing}`  | 10,000 / 1,000,000 values | Parsed text equals value      |
|  [14]   | `drafting` `sheets::compose`          | `sheet-compose/viewports`            | 4 / 64 viewports          | Viewport placement and scale  |

### [07.5]-[GEOMETRY]

| [INDEX] | [SYMBOL]                               | [ID]                                     | [SIZES]                  | [ORACLE]                  |
| :-----: | :------------------------------------- | :--------------------------------------- | :----------------------- | :------------------------ |
|  [01]   | `mesh` `boolean`                       | `mesh-boolean/{overlap,coplanar,sliver}` | 972 / 49,152 triangles   | Volume, area, Euler 2     |
|  [02]   | `mesh` `Solid::checked`                | `mesh-check/sphere`                      | 5,000 / 500,000 faces    | Valid solid accepted      |
|  [03]   | `mesh` `minkowski`                     | `minkowski/{convex,concave}`             | 1,000 / 50,000 triangles | Steiner formula           |
|  [04]   | `mesh` `reduce`                        | `mesh-reduce/sphere`                     | 50,000 / 500,000 faces   | Target count, genus 0     |
|  [05]   | `mesh` `segments`, `contours`          | `mesh-section/sphere`                    | 10 / 200 planes          | Radius, closed loops      |
|  [06]   | `mesh` `decompose`                     | `shell-decompose/nested-voids`           | 8 / 512 shells           | Void ownership by winding |
|  [07]   | `proximity` `Assembly::new`            | `bvh-build/{binned,ploc}`                | 256 / 16,384 boxes       | Leaf ids and bounds       |
|  [08]   | `proximity` `Assembly::place`          | `bvh-refit/moved-subset`                 | 256 / 16,384 boxes       | Hits equal a rebuild's    |
|  [09]   | `proximity` `rays::hits`               | `ray-hits/{coherent,shuffled}`           | 1,000 / 100,000 rays     | Brute force over elements |
|  [10]   | `proximity` `occluded`, `crossings`    | `ray-{occluded,crossings}/shuffled`      | 1,000 / 100,000 rays     | Brute force over elements |
|  [11]   | `proximity` `pairs::clashes`           | `clash/{sparse,dense}`                   | 512 / 8,192 boxes        | Brute-force pairs, depths |
|  [12]   | `proximity` `Cloud::{nearest,normals}` | `point-cloud/{knn,normals}`              | 5,000 / 1,000,000 points | Brute-force neighbors     |
|  [13]   | `proximity` `register`                 | `icp/{point,plane}`                      | 5,000 / 100,000 points   | Known isometry recovered  |
|  [14]   | `planar-geometry` `offsets::region`    | `region-offset/{convex,acute-spikes}`    | 100 / 10,000 vertices    | Steiner area if convex    |
|  [15]   | `planar-geometry` `Triangulation::new` | `cdt/{nested-holes,refined}`             | 9 / 144 islands          | Area sum, Euler count     |
|  [16]   | `planar-geometry` `cells::voronoi`     | `voronoi/clipped`                        | 100 / 10,000 sites       | Areas sum to the region   |
|  [17]   | `planar-geometry` `Region::new`        | `region-build/islands`                   | 9 / 144 islands          | Nesting of each island    |
|  [18]   | `implicit-modeling` `sample`           | `sdf-sample/{sphere,lattice}`            | 32³ / 128³ samples       | Distance and gradient     |
|  [19]   | `implicit-modeling` `meshing::mesh`    | `dual-contour/{sphere,lattice}`          | 32³ / 128³ cells         | Sphere area and volume    |
|  [20]   | `implicit-modeling` `project`          | `surface-project/lattice`                | 1,000 / 100,000 points   | Residual within tolerance |
|  [21]   | `form-finding` `relaxation`            | `relaxation/cable-net`                   | 500 / 10,000 nodes       | Equilibrium residual      |
|  [22]   | `form-finding` `densities`             | `force-density/cable-net`                | 500 / 10,000 nodes       | Zero residual             |
|  [23]   | `form-finding` `goals::optima`         | `inverse-form/multistart`                | 100 / 2,000 nodes        | Target shape reached      |

### [07.6]-[GEOSPATIAL]

| [INDEX] | [SYMBOL]                                | [ID]                               | [SIZES]                   | [ORACLE]                     |
| :-----: | :-------------------------------------- | :--------------------------------- | :------------------------ | :--------------------------- |
|  [01]   | `solar-geometry` `Occlusion::incidence` | `incidence/{open,urban-block}`     | 100 / 10,000 sensors      | Cosine open, 0 under a slab  |
|  [02]   | `solar-geometry` `Occlusion::sky_view`  | `{sun-hours,sky-view}/urban-block` | 100 / 10,000 sensors      | Open sky view equals 1       |
|  [03]   | `solar-geometry` `envelope`             | `solar-envelope/site`              | 64² / 512² cells          | Edge height from altitude    |
|  [04]   | `solar-geometry` `events`               | `ephemeris/annual`                 | 8,760 / 525,600 instants  | NREL SPA test vector         |
|  [05]   | `weather` `sky::matrix`                 | `sky-matrix/{perez,cie}`           | 145 / 2,305 patches       | Diffuse horizontal per hour  |
|  [06]   | `weather` `sky::irradiance`             | `irradiance/{open,urban-block}`    | 1,000 / 50,000 sensors    | Open field equals global     |
|  [07]   | `weather` `epw::{read,write}`           | `epw-{read,write}/annual`          | 8,760 / 87,600 records    | Write and read round trip    |
|  [08]   | `weather` `gridded::read`               | `grib-sample/affine`               | 100 / 10,000 sites        | Affine field reproduced      |
|  [09]   | `site` `Transformation::apply`          | `crs-transform/{utm,local}`        | 10,000 / 1,000,000 points | Round trip below 1 µm        |
|  [10]   | `site` `Crs::factors`                   | `scale-factors/utm`                | 10,000 / 1,000,000 points | Scale 0.9996 on the meridian |
|  [11]   | `site` `measure`                        | `survey/{plain,antimeridian}`      | 100 / 10,000 vertices     | Karney inverse distances     |

### [07.7]-[GRAPHS]

| [INDEX] | [SYMBOL]                                | [ID]                            | [SIZES]               | [ORACLE]                         |
| :-----: | :-------------------------------------- | :------------------------------ | :-------------------- | :------------------------------- |
|  [01]   | `dependency-graph` `topological`        | `topological/{layered,wide}`    | 2,000 / 100,000 nodes | Edge order, lexicographic least  |
|  [02]   | `dependency-graph` `propagate`          | `invalidation/{wave,chain}`     | 2,000 / 100,000 nodes | Released set equals reachable    |
|  [03]   | `dependency-graph` `condensed`          | `condensation/cyclic`           | 2,000 / 100,000 nodes | Tarjan partition, acyclic        |
|  [04]   | `dependency-graph` `critical::schedule` | `critical-path/layered`         | 2,000 / 100,000 nodes | Chain makespan, zero float       |
|  [05]   | `dependency-graph` `tear`               | `tear/cyclic`                   | 200 / 10,000 nodes    | Remaining graph acyclic          |
|  [06]   | `network-analysis` `geodesic`           | `centrality/{sparse,power-law}` | 1,000 / 20,000 nodes  | Independent Brandes, all origins |
|  [07]   | `network-analysis` `catchment`          | `catchment/grid`                | 1,000 / 100,000 nodes | Binomial path counts             |
|  [08]   | `network-analysis` `maximum`            | `max-flow/{sparse,power-law}`   | 1,000 / 20,000 nodes  | Max flow equals min cut          |
|  [09]   | `network-analysis` `communities`        | `leiden/planted-cliques`        | 1,000 / 20,000 nodes  | Cliques recovered                |
|  [10]   | `graph-layout` `layered::layout`        | `layered-layout/dag`            | 500 / 5,000 nodes     | Edges point down, no overlap     |
|  [11]   | `graph-layout` `force::layout`          | `force-layout/clustered`        | 500 / 5,000 nodes     | No overlap                       |
|  [12]   | `graph-layout` `export::write`          | `layout-export/{graphml,dot}`   | 500 / 5,000 nodes     | Parse back to the same graph     |

### [07.8]-[INTERCHANGE]

| [INDEX] | [SYMBOL]                      | [ID]                                 | [SIZES]                 | [ORACLE]                         |
| :-----: | :---------------------------- | :----------------------------------- | :---------------------- | :------------------------------- |
|  [01]   | `bcf` `read`, `write`         | `bcf-{read,write}/{camera,clipping}` | 10 / 500 topics         | Read of write equals the source  |
|  [02]   | `bcf` `merge`                 | `bcf-merge/overlapping`              | 100 / 10,000 topics     | Union of topics and comments     |
|  [03]   | `dwg` `read`                  | `dwg-read/{compact,complex}`         | 500 / 25,000 entities   | Entity counts by kind            |
|  [04]   | `dwg` `linework::layers`      | `dwg-linework/{inserts,splines}`     | 500 / 25,000 entities   | Stroke count, spline knots       |
|  [05]   | `dwg` `layouts::pages`        | `dwg-layouts/viewports`              | 2 / 32 viewports        | Paper border, viewport strokes   |
|  [06]   | `dwg` `write`                 | `dwg-write/{compact,complex}`        | 500 / 25,000 entities   | Counts and bounds survive a read |
|  [07]   | `ifc` `read`                  | `ifcx-read/{flat,deep}`              | 1,000 / 100,000 nodes   | Node count, attribute digest     |
|  [08]   | `ifc` `compose`, `federate`   | `ifcx-compose/{flat,deep}`           | 1,000 / 100,000 nodes   | Node count and ancestors         |
|  [09]   | `ifc` `spatial::relations`    | `ifcx-relations/building`            | 1,000 / 100,000 nodes   | Containment tree of the fixture  |
|  [10]   | `ifc` `edits::{diff,merge}`   | `ifcx-diff/edited-subset`            | 1,000 / 100,000 nodes   | Patch size equals edited nodes   |
|  [11]   | `ifc` `geometry::instances`   | `ifcx-instances/meshes`              | 100 / 10,000 meshes     | Instance count, placed bounds    |
|  [12]   | `ifc` `alignment::projection` | `alignment-project/clothoid`         | 1,000 / 100,000 queries | Projected station returns itself |

`dwg-linework/inserts` grows object count with insert count, as the ordering scan per insert reads every document object.

### [07.9]-[NETWORK]

| [INDEX] | [SYMBOL]                | [ID]                | [SIZES]                           | [ORACLE]                           |
| :-----: | :---------------------- | :------------------ | :-------------------------------- | :--------------------------------- |
|  [01]   | `http` `serve`          | `serve/{idle,busy}` | 1 / 64 connections, 1 KiB / 1 MiB | HTTP/2, status 200, echoed bytes   |
|  [02]   | `http` `serve` shutdown | `drain/in-flight`   | 1 / 64 connections                | Every in-flight response completes |

Server, runtime, and connections start in `input`, and a sample measures requests over warm connections.

### [07.10]-[NUMERICS]

| [INDEX] | [SYMBOL]                                 | [ID]                               | [SIZES]                    | [ORACLE]                   |
| :-----: | :--------------------------------------- | :--------------------------------- | :------------------------- | :------------------------- |
|  [01]   | `dynamic-simulation` `ode::trajectory`   | `ode/{tsit45,bdf}`                 | 17 / 1,000 states          | Closed-form RC modes       |
|  [02]   | `dynamic-simulation` `Free`              | `rhs/stiff`                        | 17 / 1,000 states          | Heat balance, `Zero` gate  |
|  [03]   | `dynamic-simulation` `gradient`          | `ode-gradient/{forward,adjoint}`   | 17 / 1,000 states          | Central difference         |
|  [04]   | `dynamic-simulation` `sweep`             | `ode-sweep/parameters`             | 8 / 512 parameter sets     | Sequential trajectories    |
|  [05]   | `dynamic-simulation` `master`            | `cosimulation/two-zone`            | 24 / 168 steps             | Staggered RC exchange      |
|  [06]   | `numerical-analysis` `splines::grid`     | `spline-fit/{monotone,gcv}`        | 1,024 / 16,384 sites       | Exact cubic reproduction   |
|  [07]   | `numerical-analysis` `splines::evaluate` | `spline-evaluate/{1d,3d}`          | 10,000 / 1,000,000 sites   | Analytic samples           |
|  [08]   | `numerical-analysis` `roots::bracketed`  | `roots/oscillatory`                | 100 / 10,000 roots         | Multiples of π             |
|  [09]   | `numerical-analysis` `integrate`         | `quadrature/{smooth,peaked}`       | 10 / 1,000 integrands      | ∫xᵏe⁻ˣ equals k            |
|  [10]   | `numerical-analysis` `krige`, `predict`  | `kriging-{fit,predict}/gaussian`   | 200 / 5,000 sites          | Radial field predictions   |
|  [11]   | `optimization` `pareto::rank`            | `nsga2-rank/planted-fronts`        | 1,000 / 20,000 points      | Exact fronts               |
|  [12]   | `optimization` `linear::allocation`      | `lp/{sparse,dense-panel}`          | 100 / 5,000 variables      | Planted optimum            |
|  [13]   | `optimization` `conic::solve`            | `qp/{cold,warm-start}`             | 100 / 5,000 variables      | Planted optimum            |
|  [14]   | `regression` `fit`                       | `polynomial/{weighted,huber}`      | 1,024 / 20,000 samples     | Known design and response  |
|  [15]   | `regression` `separable`                 | `nonlinear-fit/{joint,projection}` | 1,024 / 20,000 samples     | Analytic parameters        |
|  [16]   | `regression` `uncertainty`               | `covariance/{hc0,hac}`             | 1,024 / 20,000 samples     | Closed-form sandwich       |
|  [17]   | `signal-processing` `spectrum`, `signal` | `fft/{radix-2,mixed,prime}`        | 1,024 / 65,537 samples     | Parseval, inverse returns  |
|  [18]   | `signal-processing` `power::estimate`    | `welch/{mean,median}`              | 63 / 255 frames            | Calibrated analytic power  |
|  [19]   | `signal-processing` `power::banded`      | `band-power/octave`                | 10,000 / 1,000,000 samples | Band sums of a known tone  |
|  [20]   | `signal-processing` `filters::filter`    | `iir/{forward,zero-phase,bank}`    | 10,000 / 1,000,000 samples | Direct-form reference      |
|  [21]   | `signal-processing` `convolve`           | `convolution/{direct,inverse}`     | 10,000 / 1,000,000 samples | Direct sum, inverse pair   |
|  [22]   | `signal-processing` `Decay::new`         | `decay/{t30,iacc}`                 | 10,000 / 1,000,000 samples | Synthetic T60, IACC of 1   |
|  [23]   | `stats` `Summary`                        | `sketch/{sequential,parallel}`     | 100,000 / 10⁷ samples      | Moments, rank error bound  |
|  [24]   | `stats` `Saltelli::indices`              | `saltelli/ishigami`                | 10,000 / 200,000 samples   | Analytic Sobol indices     |
|  [25]   | `stats` `Morris::effects`                | `morris/linear`                    | 10 / 100 trajectories      | Mean effect is coefficient |
|  [26]   | `stats` `bootstrap`, `calibrate`         | `{bootstrap,calibration}/iid`      | 1,000 / 100,000 draws      | R̂ near 1, ESS near n       |

### [07.11]-[RUNTIME]

| [INDEX] | [SYMBOL]                            | [ID]                             | [SIZES]                   | [ORACLE]                       |
| :-----: | :---------------------------------- | :------------------------------- | :------------------------ | :----------------------------- |
|  [01]   | `telemetry` `Located::format_event` | `json-event/{4,64}-fields`       | 128 / 16,384 events       | Decoded records equal events   |
|  [02]   | `telemetry` `Json::layer` filtered  | `disabled-event/default`         | 10,000 / 1,000,000 events | No field read, `Zero` gate     |
|  [03]   | `telemetry` `RotatingFile::write`   | `rotating-write/{fits,rotates}`  | 1,000 / 100,000 lines     | Files concatenate to the input |
|  [04]   | `telemetry` OTLP export layer       | `otlp-batch/{plain,warning}`     | 512 / 10,000 spans        | Decoded spans and scope        |
|  [05]   | `process` `spawn`, `reap`           | `spawn-reap/{1,8}-children`      | 4 KiB / 256 KiB output    | Exit status, drained output    |
|  [06]   | `process` `lines`                   | `line-split/{ascii,long-lines}`  | 1 MiB / 64 MiB            | Newline split, CR stripped     |
|  [07]   | `cli` `settings::decoded`           | `settings-layer/{sparse,nested}` | 2 / 8 files               | Merged settings                |
|  [08]   | `cli` `Augmented` parse             | `cli-parse/{plain,unicode}`      | 8 / 128 arguments         | Typed subcommand and values    |

### [07.12]-[TERMINAL]

| [INDEX] | [SYMBOL]                     | [ID]                          | [SIZES]                 | [ORACLE]                     |
| :-----: | :--------------------------- | :---------------------------- | :---------------------- | :--------------------------- |
|  [01]   | `console` `cells::flattened` | `flatten/{flat,nested}`       | 4,096 / 65,536 records  | Column names, cell digest    |
|  [02]   | `console` `formats::written` | `sink/{csv,grid,json}`        | 4,096 / 65,536 records  | Parsed output equals records |
|  [03]   | `tui` session frame render   | `frame/{64,512}-bindings`     | 1,000 frames            | `TestBackend` buffer digest  |
|  [04]   | `tui` `keymap` normalization | `keymap/{ascii,mixed-script}` | 10,000 / 100,000 events | Resolved actions             |

### [07.13]-[CHANGES]

Library changes made for performance enter with the case showing them, run through `paired` against the commit before:

| [INDEX] | [CHANGE]                                  | [SITE]                               | [CASE]                                  |
| :-----: | :---------------------------------------- | :----------------------------------- | :-------------------------------------- |
|  [01]   | `algebraic_add` and `algebraic_mul` folds | `signal-processing` `power`, `decay` | `welch/mean`, `band-power/*`, `decay/*` |
|  [02]   | Borrowed log record                       | `telemetry` `Located::format_event`  | `json-event/64-fields` in `alloc`       |
|  [03]   | Renderers returning `impl Display`        | `drafting` `notation`, `dimensions`  | `notation/*`, `dimensions/*` in `alloc` |
|  [04]   | Lazy text into `Row` sinks                | `mcp` `report`, `derang` rows        | `report-layout/default` in `alloc`      |
|  [05]   | `Cow` encoders                            | `bcf` `xml::Codec::encode`           | `bcf-write/*` in `alloc`                |
|  [06]   | One collect feeding more than one output  | `typst` `export::paged`              | `typst-export/{png,svg}` at 40 pages    |
|  [07]   | Owned accumulator in a parallel fold      | `network-analysis` `geodesic`        | `centrality/*` over all origins         |
|  [08]   | Plane-metric cache per call               | `proximity` `register`               | `icp/plane`                             |
|  [09]   | `Either` in place of a one-element `Vec`  | `drafting` `Typesetter::shape`       | `glyph-outline/*` in `alloc`            |
|  [10]   | `FixedBitSet` masks                       | `planar-geometry` triangulation      | `cdt/refined`                           |
|  [11]   | Codegen hints (`#[inline]`, `#[cold]`)    | Any function                         | Case of the marked function             |

Allocation rows of rayon cases record anew once the counting allocator's shards index by thread id.

## [08]-[SOURCES]

Repository sources:
- `products/developer/nx/rust/plugin.ts`, `products/developer/nx/rust/executors/bench/{executor,reports,paired}.ts`
- `libs/typescript/developer/nx/benchmark/{gate,policy,sample,suite,ratchet}.ts`, `libs/typescript/developer/nx/workspace.ts`
- `tests/support/rust/bench/*.rs`, `tests/benchmarks/rust/*/`, `tests/benchmarks/ledger/decision.tsv`
- `docs/architecture/Rust.md`, `docs/functional/Rust.md`, `.github/workflows/{ci,host-tests}.yml`
- SDK header `sys/resource.h` `rusage_info_v6`, `rand` 0.10 `src/rngs/std.rs`

Package sources:
- [01]-[CRITERION](https://github.com/criterion-rs/criterion.rs): 0.8.2 `src/{lib,bencher,routine,analysis/mod}.rs`, `CHANGELOG.md`
- [02]-[TANGO](https://github.com/bazhenov/tango): 0.9.0 `tango-bench/src/{cli,lib}.rs`
- [03]-[GUNGRAUN](https://github.com/gungraun/gungraun): 0.20.1 `CHANGELOG.md`, `gungraun-summary/schemas/summary.v7.schema.json`
- [04]-[DIVAN](https://github.com/nvzqz/divan): Issue 10, JSON output
- [05]-[DHAT_RS](https://github.com/nnethercote/dhat-rs): `src/lib.rs` global lock and `HeapStats`
- [06]-[PERF_EVENT](https://github.com/Phantomical/perf-event): `perf-event2` 0.7 builder and group reads
- [07]-[CODSPEED](https://github.com/CodSpeedHQ/codspeed): Modes and upload
- [08]-[DARWIN_KPERF](https://crates.io/crates/darwin-kperf): Thread sampler over the private kperf framework

Projects studied:
- [01]-[RUSTC_PERF](https://github.com/rust-lang/rustc-perf): `collector/benchlib`, `collector/src/bin/rustc-fake.rs`, `site/src/comparison.rs`
- [02]-[BEVY](https://github.com/bevyengine/bevy): `benches/Cargo.toml`, `benches/src/lib.rs`, `benches/benches/bevy_ecs/main.rs`
- [03]-[TOKIO](https://github.com/tokio-rs/tokio): `benches/rt_multi_threaded.rs`, `benches/time_timeout.rs`
- [04]-[JSON_BENCHMARK](https://github.com/serde-rs/json-benchmark): `src/timer.rs`, `data/`
- [05]-[RIPGREP](https://github.com/BurntSushi/ripgrep): `crates/ignore/benches/workloads.rs`
- [06]-[REBAR](https://github.com/BurntSushi/rebar): `METHODOLOGY.md`, `benchmarks/definitions/`
- [07]-[IMAGE](https://github.com/image-rs/image): `benches/decode.rs`, `benches/encode.rs`
- [08]-[PARRY](https://github.com/dimforge/parry): `crates/parry3d/benches/common/macros.rs`
- [09]-[RAPIER](https://github.com/dimforge/rapier): `bindings/bevy_rapier/bevy_rapier_benches3d`
- [10]-[RUFF](https://github.com/astral-sh/ruff): `crates/ruff_benchmark`, `.github/workflows/ci.yaml`
- [11]-[DATAFUSION](https://github.com/apache/datafusion): `benchmarks/src/util/sampler.rs`, `benchmarks/interleave.py`, `benchmarks/compare.py`
- [12]-[POLARS](https://github.com/pola-rs/polars): `.github/workflows/benchmark-remote.yml`
- [13]-[4974](https://github.com/actions/runner-images/issues/4974): Performance counters on hosted runners
