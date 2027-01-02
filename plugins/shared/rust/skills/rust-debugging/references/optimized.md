# [RUST_OPTIMIZED]

## [01]-[SYMBOLS]

Resolve the address against the exact linked binary and its matching debug artifact. Use the build ID on ELF, UUID on Mach-O, or PDB identity on PE/COFF.

| [INDEX] | [DEBUG STORAGE] | [ARTIFACT] |
| :--- | :--- | :--- |
| [01] | `split-debuginfo = "off"` | Embedded debug info on supported targets |
| [02] | `split-debuginfo = "unpacked"` | Build objects on macOS or `.dwo` files with DWARF |
| [03] | `split-debuginfo = "packed"` | `.dSYM` on macOS, `.dwp` with DWARF, or PDB on MSVC |

- A copied executable with unpacked debug info can still name build objects at their original paths. Keep those objects available during the session
- Use LLDB's `target symbols add <program>.dSYM` to load the installed binary's matching macOS symbols
- Distinguish absent line or variable info from stripped symbol names. Dynamic exports can remain after stripping
- For a symbolized rebuild, keep the optimization level and set `debug = "full"` and `strip = "none"` in the effective profile

## [02]-[LOCATIONS]

Optimization can put one source line in several callers and keep a variable in different locations over the life of one frame.

- Breakpoint resolves in several functions -> inspect the inlined locations and select the caller that supplies the failing input
- Variable unavailable -> run `image lookup -v --show-variable-ranges -a $pc`. Stop at an address in a reported range for that variable
- No range for the value -> follow its last live operand or the instruction that consumes it
- Suspected target feature or LTO effect -> use `disassemble --frame` on the linked binary to include link-time transformations

## [03]-[PROFILE_DIFFERENCES]

For a profile-dependent failure, keep the affected profile and enable diagnostics for the suspected operation.

```bash
cargo test --profile '<profile>' -p '<package>' '<test>' \
    --config 'profile.<profile>.overflow-checks=true' \
    --config 'profile.<profile>.debug-assertions=true' -- --exact
```

- Overflow or unsafe standard-library precondition panic -> inspect the reported operation and its inputs
- Precondition in prebuilt std code -> use `-Zbuild-std` with the relevant debug settings. Use `-Zstrict-init-checks` when tracing invalid `mem::zeroed` or `mem::uninitialized` calls
- Failure only with optimization -> examine undefined behavior and vary `profile.<profile>.package.<crate>.opt-level` to localize code generation
- Panic message with missing file, line or column -> inspect `-Zlocation-detail`. Caller location is separate from debugger symbols
- For `panic = "abort"`, inspect the hook report and break on termination. For `"immediate-abort"`, stop on the trap and inspect the stack, since it bypasses the hook
- To reproduce `panic = "abort"` in libtest, add `-Zpanic-abort-tests` and select the aborting profile. Follow the subprocess to the panic

[Cargo profiles](https://doc.rust-lang.org/nightly/cargo/reference/profiles.html) · [Rustc code generation](https://doc.rust-lang.org/nightly/rustc/codegen-options/index.html) · [LLDB symbolication](https://lldb.llvm.org/use/symbolication.html)
