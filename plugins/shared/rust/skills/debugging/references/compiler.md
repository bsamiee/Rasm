# [RUST_COMPILER]

Build scripts run as programs Cargo starts, and proc macros and lint libraries run inside the compiler process. Each is debugged by launching the process Cargo runs.

## [01]-[COMMAND]

`cargo build -vv -p <package>` prints one `Running` line per process: Cargo's variables, then the program and its arguments:
- Build scripts run as a program ending `build_script_build` or `build-script-build`, its variables holding `OUT_DIR`
- Crates expanding a proc macro compile under `<sysroot>/bin/rustc --crate-name <crate>`, the macro loading from `--extern <macro crate>=<library>`
- `[profile.<profile>.build-override] debug = "full"` gives build scripts and proc macros the variable info Cargo leaves out of them

Launch that program with its arguments, `env` holding the line's variables, and `cwd` the workspace root its relative paths read from:

```text
session {"action": "launch", "language": "rust", "program": "<program of the line>", "args": ["<argument>"], "env": {"<variable>": "<value>"}, "cwd": "<workspace root>", "functions": [{"name": "<macro crate>::<fn>"}]}
```

Launch answers `stale build` for a line breakpoint in a file newer than the launched program, and `rustc` predates every source. Proc macro sessions take function breakpoints at launch and add line breakpoints through `breakpoints` after the first stop.

## [02]-[LINT_LIBRARIES]

Dylint lint libraries load into `dylint-driver`, a `rustc` wrapper built for the library's toolchain:
1. `cargo dylint --lib-path <library> -- -vv` prints the `Running` line naming `<driver> <sysroot>/bin/rustc <arguments>`
2. Drivers sit under `~/.dylint_drivers/<toolchain>/`, or where `DYLINT_DRIVER_PATH` names
3. Launch the driver with the line's arguments, `env` adding `DYLINT_LIBS` `["<library>"]` and `RUSTUP_TOOLCHAIN` `<toolchain>`
4. Function breakpoint `register_lints` stops where the library registers its passes, as library breakpoints bind once it loads
5. `DYLINT_LIST` `1` with arguments `rustc -W help` lists the library's lints and compiles no crate

`cargo dylint` builds libraries under `release` into `<target-dir>/dylint/libraries/<toolchain>/release/lib<name>@<toolchain>.<extension>`, so their variables need `debug` set in that profile, and the driver of the toolchain in the file name loads them.
