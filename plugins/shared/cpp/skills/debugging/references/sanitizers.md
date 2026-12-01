# [SANITIZERS]

Covers programs built with a sanitizer runtime, from the sets one build takes to the stop and report each leaves under the `cpp` language.

## [01]-[BUILDS]

Sanitizer builds compile optimized with `-g` and debug libc++ hardening, one set per build:

| [INDEX] | [SET]                                         | [REPORTS]                                                                   |
| :-----: | :-------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `address`, `undefined`                        | Out of bounds, use after free, return, or scope, leak, initialization order |
|  [02]   | `implicit-conversion`, `float-divide-by-zero` | Value changed by a conversion, division by zero                             |
|  [03]   | `nullability`, `local-bounds`                 | Null reaching `_Nonnull`, out of bounds in a local array                    |
|  [04]   | `thread`                                      | Data race, lock order inversion                                             |
|  [05]   | `realtime`                                    | Lock, allocation, or system call inside a `[[clang::nonblocking]]` function |
|  [06]   | `fuzzer-no-link`, `address`, `undefined`      | Crash or `address` report on an input libFuzzer generates                   |

- `undefined` reports signed overflow, a misaligned load, and a load of an invalid `bool` or enumerator, and leaves out rows [02] and [03]
- `integer` reports unsigned wrap, which hashes and random generators do on purpose, so it runs in a build of its own
- `-fno-sanitize-recover=all` ends the process at the first `undefined` report, and `-fno-omit-frame-pointer` keeps every caller in a report
- Clang refuses `address` beside `thread`, refuses `memory` on arm64 macOS, and Apple's clang refuses `realtime`
- `fuzzer-no-link` builds link `-fsanitize=fuzzer` into their harness alone, and harnesses compile as an object library outside a fuzz build, so lint reads them
- Libraries a package manager builds apart carry a sanitizer only when the toolchain file their build reads holds it: use `cpp:coding` for toolchain flags

## [02]-[STOPS]

LLDB stops at an `address`, `undefined`, or `thread` report on its own, with no breakpoint:

| [INDEX] | [SANITIZER] | [STOP]                                                       | [OPTIONS]       |
| :-----: | :---------- | :----------------------------------------------------------- | :-------------- |
|  [01]   | Address     | `exception, <kind>` (`exception, Use of deallocated memory`) | `ASAN_OPTIONS`  |
|  [02]   | Undefined   | `exception, <kind>` (`exception, Invalid shift exponent`)    | `UBSAN_OPTIONS` |
|  [03]   | Thread      | `exception, Data race detected`                              | `TSAN_OPTIONS`  |
|  [04]   | Realtime    | `signal SIGABRT`                                             | `RTSAN_OPTIONS` |
|  [05]   | Leak        | None, report printed at exit                                 | `LSAN_OPTIONS`  |

Reads at a report's stop, in order:
1. `read {"of": "frames"}` names the first frame with source, as frame 0 sits in the runtime and the snapshot can read `stop: unread`
2. `read {"of": "scopes", "frame": <n>}` at that frame
3. `read {"of": "exception"}` -> `runtime-instrumentation` with the structured report: address and kind, file, line, and column, or a race's accesses as JSON
4. `read {"of": "output", "since": 0}` -> report text with use, free, and allocation stacks, which outrank any frame

## [03]-[OPTIONS]

`<SANITIZER>_OPTIONS=help=1` on an instrumented program prints every option with its current value. Options a debug run sets:

| [INDEX] | [OPTION]                     | [DEFAULT]                                     | [SET_IT_WHEN]                                   |
| :-----: | :--------------------------- | :-------------------------------------------- | :---------------------------------------------- |
|  [01]   | `abort_on_error`             | `true` on Apple and Android, else `false`     | Linux, so a report ends in `SIGABRT` and a core |
|  [02]   | `disable_coredump`           | `true` on 64-bit                              | `0` with row [01] for a core of the report      |
|  [03]   | `halt_on_error`              | `true` for Address and Realtime, else `false` | `1` so the first report ends the run            |
|  [04]   | `detect_leaks`               | `false` on macOS, `true` on Linux             | `1` on macOS under LLVM's runtime               |
|  [05]   | `check_initialization_order` | `false`                                       | `1` for initialization order across units       |

- Apple's runtime ends with `detect_leaks is not supported on this platform` when asked for leaks
- LeakSanitizer stops the world through `ptrace` on Linux, which a debugger already holds, so a run under a debugger takes `detect_leaks=0`

## [04]-[SYMBOLIZERS]

Report frames with no file or line have one of these causes:
- Runtimes on macOS run `atos` first, which reads the debug map of a program without a dSYM
- `ASAN_SYMBOLIZER_PATH` naming `llvm-symbolizer` prints `(<program>:arm64+<offset>)` for such a program, until `dsymutil` writes its dSYM
- Linux runtimes run `llvm-symbolizer` from `PATH` over the DWARF of the ELF file
- `clang++ -print-prog-name=llvm-symbolizer` names the compiler's own symbolizer
