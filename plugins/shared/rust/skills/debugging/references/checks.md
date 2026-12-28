# [RUST_MEMORY_DIAGNOSTICS]

Choose the diagnostic by the access or ordering that can invalidate the result.

| [INDEX] | [SYMPTOM] | [DIAGNOSTIC] |
| :--- | :--- | :--- |
| [01] | Invalid Rust value, provenance, alignment, aliasing | Miri |
| [02] | Out-of-bounds access or use-after-free on a native path | AddressSanitizer |
| [03] | Uninitialized bytes crossing a native boundary | MemorySanitizer |
| [04] | Conflicting unsynchronized native accesses | ThreadSanitizer |
| [05] | Lost update or invalid atomic ordering | Miri seeds or a Loom model |
| [06] | Unreachable native allocations | LeakSanitizer |
| [07] | Reachable memory growing over time | Heap profiler and allocation owners |
| [08] | Allocation or lock on a real-time path | RealtimeSanitizer |

## [01]-[INTERPRETED_EXECUTION]

Run the failing Rust path under Miri. Read the access, allocation and deallocation sites for the reported pointer, and follow its provenance through casts and reborrows.

```bash
MIRIFLAGS='-Zmiri-many-seeds=<first>..<end>' cargo miri test -p '<package>' '<test>' -- --exact
MIRIFLAGS='-Zmiri-seed=<seed> -Zmiri-backtrace=full' cargo miri test -p '<package>' '<test>' -- --exact
```

- Record the failing seed with the test and flags. The seed affects scheduling, weak-memory choices, and allocation addresses
- Trace a reported borrow tag with `-Zmiri-track-pointer-tag=<tag>`. Use `-Zmiri-tree-borrows` to compare a different experimental aliasing model
- For code promising strict provenance, `-Zmiri-strict-provenance` rejects integer-to-pointer casts whose provenance Miri cannot recover
- Use native instrumentation for unsupported calls. Miri's experimental native FFI mode loses some checks on shared memory
- Use the libtest harness for failures caused by tests sharing a process. Nextest runs tests in separate processes

## [02]-[NATIVE_INSTRUMENTATION]

Use the failing target. Read its supported sanitizer kinds and apply the chosen flag to target crates and the standard library.

```bash
rustc -Zunstable-options --print target-spec-json --target '<target>' | jq '."supported-sanitizers"'
RUSTFLAGS='-Zsanitizer=<kind>' cargo test -Zbuild-std --target '<target>' -p '<package>' '<test>' -- --exact --no-capture
```

- Carry the original target flags into the sanitizer invocation. `CARGO_ENCODED_RUSTFLAGS` takes precedence over `RUSTFLAGS`, and either replaces Cargo's configured rustflags
- Instrument native dependencies with the matching sanitizer when their accesses or synchronization participate in the failure
- For MemorySanitizer, instrument the entire execution path and add `-Zsanitizer-memory-track-origins` to find where bytes became uninitialized
- ThreadSanitizer needs visibility of synchronization. Its model omits atomic fences and synchronization in inline assembly
- RealtimeSanitizer observes marked functions and their callees. Use `#![feature(sanitize)]` and `#[sanitize(realtime = "nonblocking")]`
- Follow both access stacks in a race report and the allocation or free stack in a memory report. Use `llvm-symbolizer` for unresolved PCs

## [03]-[SCHEDULES]

Compare the operation's allowed outcomes with the observed schedule. A lost update or a publication that observes stale data can involve only atomic accesses.

- Reproduce the ordering with Miri's seed or an existing Loom model. Loom explores interleavings of operations on its instrumented types
- For a stale atomic read, use Miri's `-Zmiri-track-weak-memory-loads` to locate the loads that observe older stores
- Use `LOOM_LOG=trace` and `LOOM_LOCATION=1` to follow the failing modeled interleaving back to the read, publication, or reclamation step
- Use the observed paths and schedules to reconstruct the ownership or happens-before relation behind the result

[Miri](https://github.com/rust-lang/miri/blob/master/README.md) · [Rust sanitizer support](https://doc.rust-lang.org/nightly/unstable-book/compiler-flags/sanitizer.html) · [Loom limitations](https://docs.rs/loom/latest/loom/#limitations-and-caveats)
