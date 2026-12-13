# [RUST_BENCHMARKS]

Guide to Rust benchmarks under `tests/benchmarks/rust/`: tools, layout, workload rules, measurements, Nx integration, and patterns.

## [01]-[PACKAGES]

Each profile takes one package, chosen by the raw samples it exports to the gate:

| [INDEX] | [PACKAGE]             | [PROFILE]      | [REASON]                                                                 |
| :-----: | :-------------------- | :------------- | :----------------------------------------------------------------------- |
|  [01]   | `criterion`           | `timing`       | Per-sample `iters` and `times` in `new/sample.json`, `--test`, `--list`  |
|  [02]   | `tango-bench`         | `paired`       | Baseline and candidate processes sampled in lockstep, per-pair CSV       |
|  [03]   | `gungraun`            | `instructions` | Callgrind counts, deterministic per input, JSON summary                  |
|  [04]   | `rasm-bench` alloc    | `alloc`        | Counting global allocator with zero, bounded, and balanced rules         |
|  [05]   | `rasm-bench` counters | `counters`     | `proc_pid_rusage` V6 on macOS, a `perf-event2` group on Linux            |
|  [06]   | `rand` `ChaCha8Rng`   | Fixtures       | Named algorithm with a stream fixed across `rand` releases and platforms |
|  [07]   | `xxhash-rust` XXH3    | Oracles        | Digest of the output facts an oracle compares                            |

Package facts the profiles rely on:
- `criterion` defaults hold 100 samples, 3 s warm-up, 5 s measurement, 1% noise, and `SamplingMode::Auto`, which turns `Flat` for long cases
- `criterion` `iter_with_large_drop` is `iter_batched` with `SmallInput`, and drops outputs after each batch's clock read
- `tango-bench` runs candidate and baseline child processes concurrently, each sample ending at a barrier on a shared-memory page
- `gungraun` names `#[benches::<id>(iter = ..)]` cases `<id>_<index>`, and its schema marks `description` unstable for identity
- `gungraun-runner` matches the library version on every runner holding Valgrind
- `cargo test --benches` runs each case once without Valgrind, the one form on macOS
- Tango runs without feature `hw-timer`, which reads x86-64 TSC ticks as nanoseconds and does nothing on arm64

Rejected packages:

| [INDEX] | [PACKAGE]                   | [REASON]                                                               |
| :-----: | :-------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `divan`                     | No machine-readable output, releases stalled                           |
|  [02]   | `codspeed-*-compat`         | Vendored older Criterion, baselines and verdicts in CodSpeed's service |
|  [03]   | `iai`, `iai-callgrind`      | Superseded by `gungraun`                                               |
|  [04]   | `dhat`                      | Global mutex and backtrace per allocation in testing mode, same series |
|  [05]   | `gungraun` perf tool        | Summary keeps mean and deviation per event, no samples for a rank test |
|  [06]   | `darwin-kperf`              | Private framework, root or private entitlement, calling thread alone   |
|  [07]   | `stats_alloc`, `peak_alloc` | No peak or no counts, and no gate                                      |
|  [08]   | `#[bench]`, `bencher`       | Nightly libtest harness with no statistics or export                   |
|  [09]   | `hyperfine`                 | Whole-process timing, spawn cost inside every sample                   |
|  [10]   | `cargo-criterion`           | Unmaintained                                                           |
|  [11]   | Tool baselines              | Criterion and `gungraun` `--save-baseline` form a second store         |

## [02]-[LAYOUT]

Each library category holds one benchmark package, `rasm-bench-<category>`, and each library crate one workload module in it:

```text
tests/benchmarks/rust/<category>/
  Cargo.toml            rasm-bench-<category>, one [[bench]] per profile, harness = false
  timing.rs             Criterion wall time
  alloc.rs              counting allocator
  counters.rs           hardware counters
  paired.rs             Tango lockstep A/B
  instructions.rs       Callgrind counts through gungraun
  workloads.rs          cases() chaining every crate module
  workloads/<crate>.rs  cases of one library crate
  fixtures/             public corpora a format reads
tests/support/rust/bench/  rasm-bench: case model, drivers, allocator, counters, exports
```

Layout rules:
- Profile roots take the profile name, as `@rasm/nx-rust` reads the profile from the `[[bench]]` name and defaults other names to `timing`
- Roots hold `mod workloads;` and one driver call, as a global allocator binds per binary
- Packages hold one root per profile, as each root is one LTO link, and an id filter selects cases (`nx bench rasm-bench-geometry -- mesh-boolean/`)
- Workload modules take the module name of the crate they measure (`workloads/planar_geometry.rs` for `rasm-planar-geometry`)
- Products (`derang`, `muxer`) join the category of the library they drive through artifact dependencies, with `metadata.nx.host` set
- Fixture binaries a case spawns take the subject they stand in for (`echo-peer`, `tui-peer`)

Case ids are Criterion full ids, `<operation>/<regime>/<size>`, and every profile reports the same id so the ledger joins them:
- `<operation>` names the library operation in its field's term (`mesh-boolean`, `bvh-build`, `fft`), never the crate alone
- `<regime>` names the input distribution that changes the algorithm's path (`coplanar`, `power-law`, `stiff`), or `default`
- `<size>` holds a count and its unit (`49152-triangles`, `1MiB`, `64-clients`), so a ledger row states its scale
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
|  [07]   | Allocation rule | `Allocation::{Zero, Bounded, Balanced}`    | Rule `alloc` applies to the case          |
|  [08]   | Pair form       | `Pairing::{Concurrent, Alternating}`       | Form `paired` takes for the case          |

## [03]-[WORKLOADS]

Cases measure one public library operation over inputs the product meets, at sizes that show its growth:
- Inputs take the product's shapes: spheres, extruded profiles with holes, façade grids, power-law graphs, stiff ODEs
- Formats with public samples (DWG, IFC, BCF, PDF, XLSX) read corpora from `fixtures/`, as generators miss what exporters write
- Generated inputs seed `rand::rngs::ChaCha8Rng::seed_from_u64`, as `StdRng` may change its stream in any `rand` release
- Sizes differ by 100x or more, the largest past the last-level cache, so the ledger shows growth and the cache cliff
- Regimes pair a typical input with the input that takes the slow path (coplanar CSG, near-collinear cleanup, prime-length FFT)
- Oracles hold an analytic value, an invariant (Euler characteristic, Parseval energy), or a reference (`petgraph::algo::dijkstra`)
- `check` runs on the first call and after the series, so a wrong result never records a sample
- Performance changes to a library enter with the case showing them, compared through `paired` against the commit before

Measured regions hold the operation alone:
- Fixture construction, oracle digests, and output inspection run in `input` and `check`, outside every measurement
- `run` takes `&I` and returns its output, and `Bencher::iter_with_large_drop` drops outputs after the clock reads
- Inputs a call consumes or mutates take `iter_batched_ref` over a clone made in setup, outside the clock
- `BatchSize::PerIteration` stays for inputs holding a resource (a socket, a child), and its overhead matters below about 35 µs per call
- Servers, runtimes, listeners, and children start once in `input`, and async calls run through `to_async(&runtime)`
- `core::hint::black_box` wraps the input at the call and the output, so no constant folds and no unread result drops
- Lazy outputs (iterators, streams) drain inside `run`, as a returned adapter measures its construction alone
- Per-query operations (one ray, one key event) run over a batch of distinct inputs, as one repeated input trains the predictor

Statistical validity comes from the sampler, never from fewer samples:
- Criterion keeps its defaults, and a long case raises `measurement_time` on its group in place of `sample_size(10)`
- Sampled counts take one fresh process per round, as the rank test reads round medians and one process gives one median

Noise sources and their control:

| [INDEX] | [SOURCE]                  | [HOST]        | [CONTROL]                                                    |
| :-----: | :------------------------ | :------------ | :----------------------------------------------------------- |
|  [01]   | P-core and E-core placing | Apple Silicon | `QOS_CLASS_USER_INTERACTIVE`, a `p_core_ratio` floor of 0.98 |
|  [02]   | Thermal and power state   | Apple Silicon | `caffeinate`, one benchmark process at a time                |
|  [03]   | Shared virtual CPUs       | Linux CI      | Callgrind and allocation counts gate, wall time never        |
|  [04]   | Frequency scaling         | Linux         | `performance` governor and boost off on owned hosts          |
|  [05]   | Code and stack placement  | Both          | Criterion and Tango `alloca` shifts, a size axis per case    |
|  [06]   | Rayon pool startup        | Both          | `rayon::broadcast` before the first measurement              |
|  [07]   | Allocator state           | Both          | Warm-up before sampling, the allocator the product links     |

## [04]-[MEASUREMENTS]

Allocation rules:
- `Reallocation::Moving` counts each growth as allocate, copy, and free, and `InPlace` measures the system allocator's realloc
- `Allocation::Zero` refuses any allocation, `Bounded { blocks, bytes }` a count past either bound, and `Balanced` retained bytes alone
- `alloc` measures the call and the drop of its output, as a balanced case returns every byte it took
- Counts cover every thread of the process, so a case joins its workers before its scope ends
- Rayon cases split work by stealing, so their counts vary per run, take `Bounded`, and gate as sampled counts
- `peak_bytes` is the heap high-water mark above the scope's entry, never resident memory
- Allocator shards index by thread id, and live and peak bytes stay process-wide, as a peak summed over shards overstates the high-water mark

Counter rules:
- `proc_pid_rusage` counts cover all threads, and `rasm-bench` declares `rusage_info_v6` from `sys/resource.h`, as `libc` and `libproc` stop at V4
- XNU folds a thread's counts into the task at its kernel entries and context switches, so workers joined before a read are current
- `p_core_ratio` (`ri_pcycles / ri_cycles`) goes to `host`, a single-threaded sample below 0.98 refuses the run, and parallel cases skip the floor
- Resident peaks (`ri_lifetime_max_phys_footprint`, `ru_maxrss`) only rise within a process, so a case's peak is `alloc` `peak_bytes`
- `rusage` reads of zero refuse the profile in place of recording zero, as hosted macOS VMs accumulate no counts
- Linux reads user-space counts as one `perf-event2` group led by `instructions`, which fails at creation on a host without a PMU
- Groups record `time_enabled` and `time_running`, and a multiplexed sample (running below enabled) refuses the case
- Callgrind serializes threads, simulates the CPU, and presents its own CPUID, so its counts compare across runner CPU models
- Callgrind toggles collection on `gungraun`'s `#[inline(never)]` shim by symbol, so the bench profile keeps symbols (no `strip`)
- Cache and branch events join a case whose change targets layout or branching (bit masks, sorted batches, column layout)

Rust libraries hold no GPU work, and Metal timing belongs to the Swift and C++ suites. I/O cases set `Throughput::Bytes`, write under `CARGO_TARGET_TMPDIR`, and state whether a read hits page cache, as every run after the first does.

## [05]-[INTEGRATION]

Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

`@rasm/nx-rust` infers one `bench` target per package holding `criterion` or `tango-bench`, executor `@rasm/nx-rust:bench`, with `cache: false` and `parallelism: false`:

| [INDEX] | [CONFIGURATION]              | [RUNS]                                                        | [RECORDS]                      |
| :-----: | :--------------------------- | :------------------------------------------------------------ | :----------------------------- |
|  [01]   | Default, `alloc`             | Allocation profile binary with `RASM_BENCH_OUTPUT` set        | Ledger rows against a baseline |
|  [02]   | `counters`                   | Counter profile binary, one fresh process per round           | Ledger rows against a baseline |
|  [03]   | `instructions`               | `gungraun` binary with `--save-summary=json`                  | Ledger rows against a baseline |
|  [04]   | `paired`                     | Base and head builds of the timing and counter roots in pairs | Ledger rows                    |
|  [05]   | `smoke`                      | `cargo bench -- --test`, each case once with its oracle       | Nothing                        |
|  [06]   | `update`, `update-<profile>` | Default or named count profile, accepted through the ratchet  | Count baseline                 |

Raw samples reach the gate through one reader per tool, and each run becomes a `Suite` (`ecosystem: rust`, `suite: <project>-<target>`) written as `suite.json` beside its raw files:
- Criterion reader divides each `new/sample.json` `times` entry by its `iters` entry, named by `benchmark.json` `full_id`
- Native reader decodes the JSON rows (`name`, `digest`, `threads`, one array per metric) a native profile writes to `RASM_BENCH_OUTPUT`
- Callgrind reader takes `Ir` from each `gungraun` summary and names row `<id>_<index>` by its index in `timing -- --list`
- Paired reader splits each Tango CSV row into base and head nanoseconds per iteration

Each profile maps its native names to canonical names, and the source decides each class:

| [INDEX] | [PROFILE]      | [NATIVE]                                | [CANONICAL]                                                 | [CLASS] |
| :-----: | :------------- | :-------------------------------------- | :---------------------------------------------------------- | :------ |
|  [01]   | `timing`       | Criterion `times / iters`               | `wall_ns`                                                   | Timing  |
|  [02]   | `paired`       | Tango CSV `baseline`, `candidate`       | `wall_ns` pair                                              | Timing  |
|  [03]   | `instructions` | Callgrind `Ir`                          | `instructions`                                              | Exact   |
|  [04]   | `counters`     | `ri_instructions`, PMU `instructions`   | `instructions`                                              | Sampled |
|  [05]   | `counters`     | `ri_cycles`, `ri_energy_nj`, PMU cycles | `cycles`, `energy_nj`                                       | Timing  |
|  [06]   | `counters`     | PMU `cache_misses`, `branch_misses`     | Same names                                                  | Sampled |
|  [07]   | `alloc`        | `threads: one` rows                     | `alloc_count`, `alloc_bytes`, `realloc_count`, `peak_bytes` | Exact   |
|  [08]   | `alloc`        | `threads: pool` rows                    | Same names                                                  | Sampled |
|  [09]   | `alloc`        | Retained bytes                          | `live_bytes`                                                | Either  |
|  [10]   | `counters`     | `ri_pcycles / ri_cycles`                | `p_core_ratio` in `host`                                    | None    |

Configuration `paired` follows gate.md [02]:
- Executor writes `git archive <base>` into `.artifacts/bench/paired/<sha>/` and builds it by `cargo bench --no-run --locked`, cached per commit
- `Pairing::Concurrent` cases (single-threaded, compute-bound) run Tango `compare` of head against base, `PAIRED_SAMPLES` 500 pairs each
- `Pairing::Alternating` cases (parallel or memory-bound) run base and head `timing` binaries in ABBA order, one Criterion process per side
- `counters` roots alternate rounds the same way and record `cycles` and `energy_nj`, which stored runs leave out
- Alternating rounds take `n ≥ max(6, ⌊log₂(2m / alpha)⌋ + 1)` pairs for the project's m timed metrics, per gate.md [03]
- Rounds compare the cases both sides hold: a case the head dropped refuses the run, and a case new in the head waits for a base holding it
- Arguments after `--` refuse the run, as both sides run one whole case list

Stored count runs take one run for exact counts, and r fresh processes per side for sampled ones with `2 / C(2r, r) < alpha / m` over m sampled metrics (gate.md [03])

Runners and the configurations each runs:

| [INDEX] | [RUNNER]                      | [CONFIGURATIONS]                                           | [GATES]                           |
| :-----: | :---------------------------- | :--------------------------------------------------------- | :-------------------------------- |
|  [01]   | Hosted `ubuntu-26.04`         | `smoke`, `alloc`, `instructions` on affected packages      | Exact counts, sampled pool rows   |
|  [02]   | Hosted `ubuntu-26.04-arm`     | `counters` after `kernel.perf_event_paranoid=2`            | Sampled `instructions` and misses |
|  [03]   | Derby                         | Nightly `counters` on x86-64                               | Sampled `instructions` and misses |
|  [04]   | Owner's Mac (`macbook-hosts`) | `paired` per pull request on dispatch, `counters`, `alloc` | Timing, counts                    |

## [06]-[PATTERNS]

`rasm-bench` owns the case model, so a workload module states fixture, call, and oracle once and every profile reads it:

```rust
pub struct Case {
    pub id: Id,
    pub throughput: Throughput,
    pub allocation: Allocation = Allocation::Balanced,
    pub pairing: Pairing = Pairing::Alternating,
    prepare: Box<dyn Fn() -> Box<dyn Workload>>,
}

pub trait Workload {
    fn time(&mut self, bencher: &mut Bencher<'_>);
    fn call(&mut self);
    fn check(&mut self) -> Result<u64, Refused>;
    fn discard(&mut self);
}

impl Case {
    pub fn new<I: 'static, O: 'static>(
        id: Id,
        throughput: Throughput,
        input: impl Fn() -> I + 'static,
        run: fn(&I) -> O,
        check: fn(&I, &O) -> Result<u64, Refused>,
    ) -> Self {
        Self { id, throughput, prepare: Box::new(move || Box::new(Prepared { input: input(), run, check, output: None })), .. }
    }
}
```

`Prepared<I, O>` implements `Workload`: `time` calls `iter_with_large_drop(|| run(black_box(&input)))`, `call` keeps one output, `check` digests and drops it, and `discard` drops it unread. Each profile calls the measurement loop compiled for its case's types, so no output is boxed:
- `timing` calls `time` inside `bench_function`, preparing on the first sample
- `alloc` measures `call` and `discard`, `counters` measures `call` and checks after, and `instructions` runs `call` in `gungraun`'s shim
- `paired` prepares concurrent cases in Tango's sampler factory and moves the workload into `Bencher::iter`, as both factory calls need a sampler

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
            Id::new("mesh-boolean", placement, Size::new(triangles, "triangles")),
            Throughput::Elements(triangles),
            move || (placement, placement.csg(divisions)),
            |(_, csg)| boolean(csg, None, None),
            |(placement, _), solid| placement.watertight(solid),
        )
    })
}
```

`Placement::csg` builds a pair of refined boxes at the regime's offset, and `Placement::watertight` checks analytic volume, area, and Euler characteristic of the `Result<Option<Solid>, MeshError>` it receives.

Drivers group consecutive cases by operation, build each fixture lazily, and recheck after the series:

```rust
pub fn timing(cases: impl IntoIterator<Item = Case>) -> Result<(), Refused> {
    let mut criterion = Criterion::default().configure_from_args();
    cases
        .into_iter()
        .chunk_by(|case| case.id.operation)
        .into_iter()
        .try_for_each(|(operation, mut family)| {
            let mut group = criterion.benchmark_group(operation);
            family.try_for_each(|case| {
                let held = LazyCell::new(|| must(case.prepared()));
                group.throughput(case.throughput.clone()).bench_function(case.id.parameter(), |bencher| held.time(bencher));
                LazyCell::get(&held).map_or(Ok(()), Held::recheck)
            })
        })
        .map(|()| criterion.final_summary())
}
```

`Case::prepared` runs `input`, one `call`, and the first `check`, returning `Held` (the workload in a `RefCell` beside its digest). `Held::recheck` repeats `call` and `check` against that digest, and a filter that skips a case leaves its fixture unbuilt.

Profile roots bind their allocator and call one driver:

```rust
#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc::new(System, Reallocation::Moving);

mod workloads;

fn main() { must(rasm_bench::alloc(&ALLOCATOR, workloads::cases())) }
```

One case model serves every driver, as `Bencher::iter`, `iter_with_large_drop`, Tango's `benchmark_fn`, and its `Bencher::iter` all bound their closures by `FnMut`, and `run` is a plain `fn` over a prepared input that holds no closure state.

Anti-patterns and their rebuild:

| [INDEX] | [ANTI_PATTERN]                                       | [REBUILD]                                                |
| :-----: | :--------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | One size per operation                               | `SIZES` axis spanning 100x or more                       |
|  [02]   | Case over a getter, constructor, or newtype          | Case of the operation calling it                         |
|  [03]   | Runtime, listener, or child built per iteration      | Built once in `input`, `to_async(&runtime)` for requests |
|  [04]   | Input clone inside the timed closure                 | `iter_batched_ref` over a clone made in setup            |
|  [05]   | `iter_batched(\|\| (), .., BatchSize::PerIteration)` | `iter_with_large_drop`                                   |
|  [06]   | One input repeated by a hand loop inside `iter`      | Batch of distinct inputs, `Throughput::Elements(n)`      |
|  [07]   | Runner and case model copied per package             | `rasm-bench` case model and drivers                      |
|  [08]   | `StdRng`, or a seeded wrapper over it                | `ChaCha8Rng::seed_from_u64` at the fixture               |
|  [09]   | Criterion `Measurement` over rusage counters         | `counters` profile                                       |
|  [10]   | Case timing a dependency alone                       | Case of the library code calling it                      |
|  [11]   | Fused operations under one id                        | One id per public operation                              |
|  [12]   | Sampled counts from one process                      | Rounds of gate.md [03], one process each                 |
|  [13]   | `#[inline]` or `#[cold]` with no measured effect     | Hint removed, or kept beside the `paired` case           |
