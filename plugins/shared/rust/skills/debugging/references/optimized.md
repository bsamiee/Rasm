# [RUST_OPTIMIZED]

Optimized and installed binaries answer by what their profile left. Use `tool:debugging` for crash reports, cores, and address lookup.

## [01]-[DEBUG_INFO]

| [INDEX] | [PROFILE_KEY]                         | [LEAVES]                                                   |
| :-----: | :------------------------------------ | :--------------------------------------------------------- |
|  [01]   | `debug = false`, `release` default    | Function names, no file, line, or variable                 |
|  [02]   | `split-debuginfo = "unpacked"`, macOS | Debug info in the build's object files                     |
|  [03]   | `split-debuginfo = "packed"`          | `<program>.dSYM` on macOS, `.dwp` on Linux, `.pdb` on MSVC |
|  [04]   | `strip = "debuginfo"`                 | Names, no debug info                                       |
|  [05]   | `strip = "symbols"`                   | Neither, so no function breakpoint binds                   |

- `nm -ap <program> | rg ' OSO '` lists the object files an unpacked macOS binary reads, each by absolute path and lost with the build folder
- `xcrun dwarfdump --uuid <program> <program>.dSYM` prints one UUID twice for a pair LLDB matches
- `nm <program> | rg -c rust_panic` prints nothing for a binary stripped of symbols

## [02]-[STOPS]

- Line breakpoints bind a location per inlined copy or answer `moved to line <n>`, and a stop can land in an inlined std frame above the program's
- Function breakpoints bind the out-of-line copy, which inlined callers never run, so a line breakpoint inside the function stops in place of one
- Variables optimized away leave no `local` row, and an absent one is neither zero nor `None`

## [03]-[PANIC_RECORDS]

- `panicked at <file>:<line>:<column>` and its message survive optimization and stripping
- Binaries stripped of symbols print an empty `RUST_BACKTRACE=1` backtrace, and `RUST_BACKTRACE=full` prints addresses alone
- Binaries keeping symbols print function names, with files and lines where debug info sits beside them or in their named objects
- Test harnesses ignore the profile's `panic` strategy, so a `panic = "abort"` path needs the program itself
