# [RUST_BENCHMARKS]

Measure the public operation a caller pays for. Give each case an input regime, a primary metric and a specific implementation change that would move it.

## [01]-[WORKLOAD]

Separate construction from reuse where callers do both. A substring searcher used once pays to construct and search. A caller that searches many buffers with one searcher pays construction once. Keep both cases and use the same corpus to expose changes in either cost. [memchr benchmarks](https://github.com/BurntSushi/memchr#why-is-the-standard-librarys-substring-search-so-much-slower)

Reset destructive inputs to the same logical state for every call. When a caller keeps a cache or reuses capacity, measure a fixed sequence of calls from the same starting state. The Rust compiler suite separates full builds, unchanged incremental builds and incremental builds after a specified patch. Each iteration starts from a fresh copy of the prepared directory. [Rust compiler benchmark collector](https://github.com/rust-lang/rustc-perf/blob/main/collector/src/compile/benchmark/mod.rs)

Build the workload as runtime data and pass operands through `std::hint::black_box` at the measured call. Return the output to the runner's sink. Realize a lazy value as far as the caller does, such as traversing an iterator or collecting a stream. The optimization barrier is best effort and belongs at the harness boundary. [Rust nightly `black_box`](https://doc.rust-lang.org/nightly/std/hint/fn.black_box.html)

## [02]-[MEASURED_REGION]

Choose Criterion's timing loop from the input and output lifetimes. [Criterion `Bencher`](https://docs.rs/criterion/latest/criterion/struct.Bencher.html)

| Caller cost | Timing loop |
| :---------- | :---------- |
| Call and result destruction, or a result with negligible destruction cost | `iter` |
| Call with a costly output drop that the caller defers | `iter_with_large_drop` |
| Call takes ownership of a fresh input | `iter_batched` constructs inputs outside the clock and measures work such as drops performed inside the operation |
| Call borrows fresh input with setup-owned teardown | `iter_batched_ref` constructs before timing and drops inputs and returned outputs afterward |
| Operation spans a process boundary or supplies its own timing interval | `iter_custom` |

Batches keep multiple fixtures or outputs live. Choose a batch size that preserves the caller's working set and cache behavior. Use `BatchSize::PerIteration` when each fixture holds a scarce resource. [Criterion `BatchSize`](https://docs.rs/criterion/latest/criterion/enum.BatchSize.html)

For async work, reuse the runtime when callers reuse it and measure through the awaited result. Keep task completion and result consumption inside the interval when the caller pays for them. Criterion's async batched methods take a callback returning one fixed future type. Pass owned setup through `AsyncBencher::iter_batched` for a future that owns its input. To borrow mutable input across suspension, put both the fixture and the timed loop inside the future passed to `iter_custom`. [Criterion `AsyncBencher`](https://docs.rs/criterion/latest/criterion/struct.AsyncBencher.html)

## [03]-[METRICS]

- Measure elapsed time on the native workload for latency, parallel speedup and subprocess work. Reproduce the production Cargo profile, resolved features, target CPU and code generation settings. Keep them fixed between revisions except for the setting under study. [Cargo profiles](https://doc.rust-lang.org/nightly/cargo/reference/profiles.html), [rustc code generation options](https://doc.rust-lang.org/nightly/rustc/codegen-options/index.html)
- Use hardware events for a mechanism the wall clock cannot identify, such as cache misses after a layout change. Record event scope and CPU model. A thread counter measures the thread on which it is attached, so process and worker coverage are part of the benchmark design. [Linux `perf_event_open`](https://man7.org/linux/man-pages/man2/perf_event_open.2.html)
- Use Callgrind instruction counts to detect added CPU work on a stable single-threaded path. Compare Callgrind to Callgrind on the same build configuration. Keep input preparation and result teardown outside the counted operation with Gungraun's setup and teardown functions. Use native elapsed time to establish a speedup. [Callgrind manual](https://valgrind.org/docs/manual/cl-manual.html), [Gungraun library benchmarks](https://docs.rs/gungraun/latest/gungraun/attr.library_benchmark.html)
- Attach an allocation budget to the scope that owns it. A global allocator counter observes calls that reach the instrumented allocator. An optimized build can eliminate or merge allocations, and a whole-process count can include neighboring work. State the allocator and scope with the result. [Rust nightly `GlobalAlloc`](https://doc.rust-lang.org/nightly/std/alloc/trait.GlobalAlloc.html)
