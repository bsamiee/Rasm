# [RUST_CHECKS]

Checks find undefined behavior, memory errors, and races a stop cannot show, on the paths and schedules a run executes. Clean runs prove nothing about other paths or schedules.

## [01]-[CHOICE]

| [INDEX] | [QUESTION]                                                    | [CHECK]                    |
| :-----: | :------------------------------------------------------------ | :------------------------- |
|  [01]   | Dangling pointer, invalid value, aliasing, alignment, or leak | Miri                       |
|  [02]   | Race between threads of one process                           | Miri, else ThreadSanitizer |
|  [03]   | Memory error across FFI, system calls, or code Miri refuses   | AddressSanitizer           |
|  [04]   | Uninitialized read across FFI                                 | MemorySanitizer on Linux   |
|  [05]   | Broken precondition of an unsafe std call                     | Debug build, checked std   |

## [02]-[MIRI]

Miri interprets Rust and runs no foreign code:
1. `cargo miri --version` prints a version, `is not installed` -> `rustup component add miri`
2. `cargo miri nextest run -p <package> -E 'test(=<test>)'` prints `error: Undefined Behavior: <access>` with its allocation and free sites, or passes
3. `unsupported operation: can't call foreign function` -> the path leaves Rust, take a sanitizer
4. `not available when isolation is enabled` -> `MIRIFLAGS="-Zmiri-disable-isolation"` gives the run real files, clocks, and environment
5. `MIRIFLAGS="-Zmiri-many-seeds=0..16" cargo miri test -p <package> <test>` runs 16 schedules and prints `FAILING SEED: <n>`
6. `MIRIFLAGS="-Zmiri-seed=<n>"` repeats that schedule, and `-Zmiri-backtrace=full` prints its backtrace unpruned

nextest runs each test in its own process, so a race between tests needs `cargo miri test`. `cargo miri clean` rebuilds a stale Miri sysroot.

## [03]-[SANITIZERS]

Sanitizers need a nightly compiler and component `rust-src`, and each target lists its own:

```bash
rustc -Zunstable-options --print target-spec-json --target <triple> | jq '."supported-sanitizers"'
cargo --config 'build.rustflags=["-Zsanitizer=<kind>"]' test -Zbuild-std --target <triple> --target-dir <folder of kind> -p <package> <test> -- --nocapture
```

- `--config` merges with a project's `build.rustflags`, where `RUSTFLAGS` replaces them
- `cargo -Zunstable-options --config '<same>' config get build.rustflags --format=json-value` prints the merged list
- `--target` keeps build scripts and proc macros uninstrumented, also where it names the host
- `-Zbuild-std` instruments std, and ThreadSanitizer and MemorySanitizer report false races and reads without it
- Reports open `ERROR: AddressSanitizer: <kind>` or `WARNING: ThreadSanitizer: data race`, with the stack of each access
- Frames naming mangled `_R` symbols -> `<KIND>_OPTIONS=external_symbolizer_path=<llvm-symbolizer>` prints Rust paths and lines

| [INDEX] | [KIND]     | [OPTION]                                     | [LIMIT]                                  |
| :-----: | :--------- | :------------------------------------------- | :--------------------------------------- |
|  [01]   | `address`  | `ASAN_OPTIONS=detect_leaks=1` on macOS       | Misses aliasing and invalid values       |
|  [02]   | `thread`   | `TSAN_OPTIONS=halt_on_error=1`               | Atomic fences and inline assembly unseen |
|  [03]   | `leak`     | `LSAN_OPTIONS`                               | Linux targets, `address` reports leaks   |
|  [04]   | `memory`   | `-Zsanitizer-memory-track-origins`           | Linux, every native library instrumented |
|  [05]   | `realtime` | `#[sanitize(realtime = "nonblocking")]` mark | Marked functions and their callees       |

## [04]-[CHECKED_STD]

Debug builds check the preconditions of unsafe std calls inlined into the program and abort with `unsafe precondition(s) violated: <precondition>`. Checked std rebuilds std with its own assertions, foreign calls included:

```bash
cargo --config 'build.rustflags=["-Cdebug-assertions=on","-Coverflow-checks=on","-Zub-checks=yes","-Zextra-const-ub-checks","-Zstrict-init-checks"]' test -Zbuild-std --target <triple> --target-dir <folder> -p <package> <test>
```
