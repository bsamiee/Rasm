# [RUST_CHECKS]

Checks find undefined behavior, memory errors, and races a stop cannot show, on the paths and schedules a run executes.

## [01]-[CHOICE]

| [INDEX] | [QUESTION]                                                    | [CHECK]                                     |
| :-----: | :------------------------------------------------------------ | :------------------------------------------ |
|  [01]   | Dangling pointer, invalid value, aliasing, alignment, or leak | Miri                                        |
|  [02]   | Race between threads of one process                           | Miri, ThreadSanitizer on paths Miri refuses |
|  [03]   | Memory error across FFI, system calls, or code Miri refuses   | AddressSanitizer                            |
|  [04]   | Uninitialized read across FFI                                 | MemorySanitizer on Linux                    |
|  [05]   | Allocation, lock, or system call inside a real-time function  | RealtimeSanitizer                           |
|  [06]   | Broken precondition of an unsafe std call                     | Debug build, then checked std               |
|  [07]   | Failure an optimized build alone shows                        | Optimized build with checks, then Miri      |

## [02]-[MIRI]

Miri interprets the program's Rust, std included, and reports language UB with the allocation and free sites of each access:
1. `cargo miri nextest run -p <package> -E 'test(=<test>)'` prints `Undefined Behavior: <access>` or `memory leaked: <allocation>`, or passes
2. `can't call foreign function` from a C library -> `MIRIFLAGS=-Zmiri-native-lib=<library>` runs its functions natively, unchecked
3. `unsupported operation` from a system call or code Miri cannot interpret -> take a sanitizer
4. `not available when isolation is enabled` -> `MIRIFLAGS=-Zmiri-disable-isolation` gives the run real files, clocks, and environment
5. `tag does not exist in the borrow stack` -> rerun with `MIRIFLAGS=-Zmiri-tree-borrows`, and rebuild the access until both aliasing models pass
6. `MIRIFLAGS="-Zmiri-many-seeds=<first>..<end>"` on the same command runs one schedule per seed and prints `FAILING SEED: <n>`
7. `MIRIFLAGS="-Zmiri-seed=<n> -Zmiri-backtrace=full"` repeats that schedule with its backtrace unpruned

nextest runs each test in its own process, and a race between tests needs `cargo miri test`.

## [03]-[SANITIZERS]

Sanitizers instrument each crate a run compiles, and each target lists its own kinds:

```bash
TARGET=$(rustc --print host-tuple)
rustc -Zunstable-options --print target-spec-json --target "$TARGET" | jq '."supported-sanitizers"'
cargo --config 'build.rustflags=["-Zsanitizer=<kind>"]' test -Zbuild-std --target "$TARGET" -p <package> <test> -- --nocapture
```

- `--config` appends to `build.rustflags`, and `RUSTFLAGS` or a `target.<triple>.rustflags` row replaces that list, sanitizer flag included
- `--target` leaves build scripts and proc macros uninstrumented, even when it names the host
- Native code compiled without `-fsanitize=<kind>` runs unchecked, and `cc` build scripts read the flag from `CFLAGS_<target>`
- `-Zbuild-std` instruments std, and ThreadSanitizer and MemorySanitizer report false races and reads without it
- Reports open `ERROR: <Name>Sanitizer: <defect>`, or `WARNING: ThreadSanitizer: data race`, with the stack of each access
- Frames naming mangled `_R` symbols -> `<KIND>_OPTIONS=external_symbolizer_path=<llvm-symbolizer>` prints Rust paths and lines

Each kind takes its runtime options or source marks:

| [INDEX] | [KIND]     | [OPTION]                                                    | [LIMIT]                                  |
| :-----: | :--------- | :---------------------------------------------------------- | :--------------------------------------- |
|  [01]   | `address`  | `ASAN_OPTIONS=detect_leaks=1`, Apple targets leaving it off | Misses aliasing and invalid values       |
|  [02]   | `thread`   | `TSAN_OPTIONS=halt_on_error=1:enable_adaptive_delay=1`      | Atomic fences and inline assembly unseen |
|  [03]   | `leak`     | `LSAN_OPTIONS=report_objects=1`                             | Linux targets, leaks alone               |
|  [04]   | `memory`   | `-Zsanitizer-memory-track-origins`                          | Linux, every native library instrumented |
|  [05]   | `realtime` | `#[sanitize(realtime = "nonblocking")]` on a function       | Marked non-async functions and callees   |

`enable_adaptive_delay=1` injects delays at synchronization points and atomic operations to expose races the run's own schedule hides.

## [04]-[CHECKED_STD]

Generic and inlined std functions a crate with debug assertions instantiates check unsafe preconditions and abort with `unsafe precondition(s) violated: <precondition>`. Std code compiled before distribution runs unchecked, and `-Zbuild-std` compiles std under the run's profile, `debug_assert!` and precondition checks included:

```bash
cargo --config 'build.rustflags=["-Zstrict-init-checks"]' test -Zbuild-std --target "$(rustc --print host-tuple)" -p <package> <test>
```

- `-Zstrict-init-checks` extends the panics of `mem::zeroed` and `mem::uninitialized` to every type their value is invalid for

## [05]-[OPTIMIZED_ONLY]

Optimized profiles turn off `overflow-checks` and `debug-assertions`, and optimization acts on undefined behavior a debug build runs through:

```bash
cargo --config 'profile.<profile>.overflow-checks=true' --config 'profile.<profile>.debug-assertions=true' test --profile <profile> -p <package> <test>
```

- Overflow or broken precondition -> the run panics or aborts at its site
- Failure persisting with both checks on -> Miri over the failing test
- `--config 'profile.<profile>.package.<crate>.opt-level=0'` on one crate at a time finds the crate whose optimization changes the result
