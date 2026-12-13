# [RUST_OPTIMIZED]

Profiles decide what an optimized or installed binary keeps for a stop or backtrace to read.

## [01]-[DEBUG_INFO]

Profile keys decide where debug info sits and whether an installed copy still reaches it:

| [INDEX] | [PROFILE_KEY]                                         | [LEAVES]                                                                     |
| :-----: | :---------------------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `strip = "debuginfo"`, or `debug = false` alone       | Function names, no file, line, or variable, std's frames included            |
|  [02]   | `split-debuginfo = "off"`, Linux default              | Debug info inside the binary, which installed copies keep                    |
|  [03]   | `split-debuginfo = "unpacked"`, Cargo's macOS default | Debug info in `build-dir` objects, `.o` on macOS and `.dwo` on Linux         |
|  [04]   | `split-debuginfo = "packed"`                          | `<program>.dSYM` on macOS, `.dwp` on Linux, `.pdb` on MSVC                   |
|  [05]   | `strip = "symbols"`                                   | No names or debug info, so no function breakpoint or `rust_panic` stop binds |

- Locals in optimized code -> rebuild with `--config 'profile.<profile>.debug="full"'`, which keeps optimization
- `[profile.<profile>.package.<crate>]` rows keep their own `debug` over that flag
- `nm <program> | rg -c rust_panic` printing nothing marks a binary stripped of symbols
- Installed `unpacked` copies read lines from `build-dir` objects by path, and lose each one `cargo clean` deletes or a rebuild replaces
- `.dSYM` left beside the build's copy -> `repl` `target symbols add <program>.dSYM` loads it for an installed copy

## [02]-[STOPS]

Optimization inlines, moves, and drops the code and values a stop reads:
- Line breakpoints bind a location per inlined copy or answer `moved to line <n>`, and a stop can land in an inlined std frame above the program's
- Function breakpoints bind inlined copies only in crates with full debug info, beside the out-of-line copy LTO drops once every caller inlines it
- Variables the optimizer dropped at the stop's address read as unavailable or hold no `local` row, and neither state means zero or `None`
- `repl` `image lookup -v --show-variable-ranges -a $pc` lists each variable's live ranges
- Variable dead at the stop -> `repl` `breakpoint set -a <address>` inside its range reads it

## [03]-[PANIC_RECORDS]

Panic output reads the binary's symbols and debug info, and the profile's `panic` strategy decides what prints and where the process stops:
- `panicked at <file>:<line>:<column>` and its message survive optimization and stripping
- Locations reading `<redacted>` for a file or `0` for a line or column come from `-Zlocation-detail` omitting that part
- Binaries stripped of symbols print an empty `RUST_BACKTRACE=1` backtrace, and `RUST_BACKTRACE=full` prints addresses alone
- Binaries keeping symbols print function names, with files and lines where debug info sits beside them or in their named objects
- `panic = "abort"` prints the message and backtrace and stops at `rust_panic`, then ends on `signal SIGABRT` running no destructor
- `panic = "immediate-abort"` prints no message or location, and the process ends on a trap instruction a launch stops at in the panicking frame
- Tests build under `unwind` in every profile, and `cargo test -Zpanic-abort-tests --profile <abort profile>` runs each aborting in its own process
