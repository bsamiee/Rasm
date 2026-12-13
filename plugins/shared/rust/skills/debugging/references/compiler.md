# [RUST_COMPILER]

Compile-time failures trace to a process Cargo starts: `rustc` for diagnostics, proc macros, and lint libraries, and a program of its own for each build script.

## [01]-[DIAGNOSTICS]

One failed site prints a chain of diagnostics, the first one rustc emits its root and the rest following from it:
- Refused method calls (ambiguous, missing, wrong generic arguments) leave the result unresolved, each later use reporting again (E0599 on `!`)
- Attribute macros failing to parse replace their item with the error, so imports the item read report unused and its uses report it missing
- Macro parsers refusing syntax rustc accepts (nightly blocks) error at its token, naming no macro, and it parses in a plain function the item calls

`cargo check` prints each crate's diagnostics in the order rustc emits them, parse and expansion errors before type errors and lints, so a site's root leads its chain even where a follower sits at an earlier line:

```bash
cargo check -p <package> --all-targets --message-format=json | jq -r 'select(.reason == "compiler-message" and .message.spans != []) | .message | [.level, (first(.spans[] | select(.is_primary)) // .spans[0] | "\(.file_name):\(.line_start)"), .code.code, .message] | @tsv'
```

| [INDEX] | [FOUND]                                                          | [REBUILD]                                       |
| :-----: | :--------------------------------------------------------------- | :---------------------------------------------- |
|  [01]   | Edit at a follower (import deleted as unused, binding annotated) | First diagnostic fixed, followers left unedited |

## [02]-[LAUNCHES]

`cargo build -vv -p <package>` prints one `Running` line per process it starts, Cargo's variables first, then the program and its arguments:
- Units Cargo holds fresh print `Fresh` and no `Running` line until `cargo clean -p <package>` clears them from the run's target folder
- Build scripts run as `build-script-build`, variables holding `OUT_DIR`, and print their output prefixed `[<package> <version>]`
- Crates expanding a proc macro compile under `<sysroot>/bin/rustc --crate-name <crate>`, the macro loading from `--extern <macro crate>=<library>`
- Build scripts and proc macros compile under `build-override`, which leaves them no locals

Launches take the line's program, arguments, and variables as `env`:
- Build scripts launch with `cwd` `CARGO_MANIFEST_DIR`
- `rustc` lines, a wrapper before `rustc` included, launch with `cwd` the workspace root, as member source paths in their arguments are relative to it
- Breakpoints in macro source bind once expansion loads the macro library

`cargo rustc` passes flags to one target (`--lib`, `--bin <bin>`, `--test <test>`) of the crate expanding the macro:

```bash
cargo rustc -p <package> <target> -- -Zproc-macro-backtrace
cargo rustc -p <package> <target> --profile check -- -Zunpretty=expanded
```

- `proc macro panicked` -> first command prints the macro's backtrace beside its message
- Wrong expansion -> second command prints the crate after expansion

## [03]-[LINT_LIBRARIES]

Dylint lint libraries load into `dylint-driver`, a `rustc` wrapper built per toolchain:
1. `cargo dylint --lib <name> -p <package> -- -vv` prints the `Running` line naming `<driver> <sysroot>/bin/rustc <arguments>`
2. Fresh packages print no driver line until `cargo clean -p <package> --target-dir <target-dir>/dylint/target/<toolchain>`, where checks run
3. Launch the driver with the line's arguments, `env` adding `DYLINT_LIBS` `["<library>"]`, which `cargo dylint` sets and the line omits
4. `DYLINT_LIBS` paths name `lib<name>@<toolchain>.<extension>` files from `<target-dir>/dylint/libraries/<package>-<hash>/release/`
5. Function breakpoint `<name>::register_lints` stops where the library registers its passes, as library breakpoints bind once the driver loads it
6. `DYLINT_LIST` `1` with arguments `rustc -W help` stops at the same breakpoint, prints the library's lints, and compiles no crate
