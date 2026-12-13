# [RASM_BENCH]

Shared benchmark fixtures, allocation accounting, hardware counters, and reports.

## [01]-[ALLOCATION]

Install `CountingAlloc::new(System, Reallocation::InPlace)` or `CountingAlloc::new(System, Reallocation::Moving)` as the global allocator of a dedicated allocation binary. Criterion wall-time and Tango binaries use the system allocator without hooks.

- Initialize fixtures and Rayon workers before `measure`, join every worker by its return, and leave unrelated allocation activity outside its scope
- Keep the preexisting allocation baseline intact and drop measured temporary outputs before returning a digest
- `allocs` and `bytes_allocated` count successful requests, including the full new size of a realloc
- `deallocs` counts releases, including replacement of the old block on realloc
- `peak_live_bytes` measures maximum requested live bytes above the entry baseline, `live_bytes` measures net retained bytes
- `Reallocation::Moving` allocates each replacement before copying and releasing the old block, so the peak includes both blocks, and `Reallocation::InPlace` forwards to the inner allocator's realloc
- Use `require_zero_alloc` for steady-state operations and `require_no_retained` for balanced allocation scopes
- Install `dhat::Alloc` in a dedicated `heap` bench target and report `measure_heap` samples through `NativeReport::heap`
- DHAT excludes blocks allocated before profiling

## [02]-[COUNTERS]

`RusageCounters::measure` subtracts macOS process instruction and cycle totals and returns absolute footprint and resident size at the end of each sample. Unsupported hosts fail with `UnsupportedCounters` rather than supplying zero hardware counts.

`request_interactive_qos` requests interactive scheduling for the calling macOS thread. QoS does not establish P-core residency, and `RUSAGE_INFO_V4` lacks P/E-core instruction totals.

Use `InstructionMeasurement` in dedicated Criterion counter measurements, never as a wall-time measurement.

## [03]-[REPORTS]

- Seed fixtures with `SeededRng` and verify independent expected results with `assert_digest` before timed loops, including smoke runs
- Use `core::hint::black_box` on measured inputs and outputs when needed to keep work observable
- Use Criterion's standard raw timing output, Nx sets `CRITERION_HOME` automatically
- Parse `NativeOptions` with `clap::Parser` in allocation and counter binaries, Nx sets `RASM_BENCH_OUTPUT` to the destination file
- Use `NativeReport::allocation`, `NativeReport::heap`, or `NativeReport::counters` with nonempty sample series and verified digest
  - Allocation reports reject retained bytes
  - Counter samples require nonzero retired instructions and cycles
- Finish with `NativeOptions::write` to serialize one profile's report rows
- Use `must` at infallible benchmark entry points to turn rejected checks into process failures
