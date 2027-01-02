---
name: rust-debugging
description: "Use when Rust fails to compile, crashes, stalls, or changes under optimization, covering compiler diagnostics, debugger sessions, suspension, and memory faults"
---

# [RUST_DEBUGGING]

Launch or attach to the process that runs the failing code. Keep its inputs, features, target, and profile when collecting evidence.

- Use `tool:tool-debugging` for debugger sessions and crash reports
- Use `rust:rust-build` for profile and toolchain configuration
- Use `rust:rust-testing` for test selection and suite execution

[REFERENCES]:

- [01]-[COMPILER](references/compiler.md) for compiler diagnostics, expansion, and build-time processes
- [02]-[ASYNC](references/async.md) for stalled futures, suspended resources, and interrupted operations
- [03]-[CHECKS](references/checks.md) for undefined behavior, native memory faults, and schedules
- [04]-[OPTIMIZED](references/optimized.md) for split symbols, optimized values, and profile-dependent failures

## [01]-[ARTIFACTS]

Use Cargo's executable path or the test runner's binary path and working directory. Attach to the process running the code.

```bash
cargo build -p '<package>' --bin '<bin>' --profile '<profile>' --message-format=json |
    jq -Rr --arg bin '<bin>' 'fromjson? | select(.reason == "compiler-artifact" and .target.name == $bin) | .executable // empty'
cargo nextest list -p '<package>' --cargo-profile '<profile>' --message-format json -E 'test(=<test>)' |
    jq '."rust-suites"[] | select(any(.testcases[]; ."filter-match".status == "matches")) | {program: ."binary-path", cwd}'
```

- Use the artifact's `manifest_path` when multiple packages produce binaries with the same name
- Launch a libtest binary with its full test name and `--exact --no-capture`
- For nextest's environment, add `--debugger 'rust-lldb --'` to the matching `cargo nextest run` invocation
- Add `-Zunstable-options --unit-graph` to the affected Cargo build command to read `.units[].profile.debuginfo` without compiling
- Set `--config 'profile.<profile>.package.<crate>.debug="full"'` for the dependency whose variable or type information you need

## [02]-[SOURCES]

Use sources and formatters from the artifact's toolchain. Match `/rustc/<hash>` against `rustc +<toolchain> -vV` and locate sources with `rustc +<toolchain> --print sysroot`.

- Map `/rustc/<hash>` to `<sysroot>/lib/rustlib/src/rust` in CodeLLDB's `sourceMap` or LLDB's `target.source-map`
- Set CodeLLDB's `sourceLanguages` to `["rust"]` and `lldb.script.lang.rust.sysroot` to the artifact's sysroot
- Launch through the matching `rust-lldb` to load formatters and Cargo's `<binary>.trim-paths.json` sidecar when present

## [03]-[STOPS]

- `breakpoint set -n '<crate>::<module>::<function>'` selects the Rust function. `main` can also resolve to the executable entry point
- `breakpoint set -r '^<crate>::<module>::<function>'` finds generic instantiations when a bare spelling has no locations
- Open formatted enum payloads and pointer contents as children. Inspect raw storage when a formatter's summary hides the field under investigation
- Use CodeLLDB's simple evaluator for fields and indexes in expressions and breakpoint conditions. `/nat` selects LLDB's native evaluator
- Clear LLDB's `target.process.thread.step-avoid-regexp` when the debugger skips standard-library frames you need

## [04]-[PANICS]

Enable CodeLLDB's Rust panic exception breakpoint or run `breakpoint set -n rust_panic` in LLDB. The panic hook normally emits its report before this stop. Follow the assertion or bounds-check frames to the application call site.

- Unwinding can reach a test harness, task runtime, or `catch_unwind`. Trace a returned `Err` at its creation or conversion site
- Non-unwinding panics can stop on `SIGABRT`. Inspect the abort stack and the panic location in stderr
- Set `RUST_BACKTRACE=1` or `full` before launch for the hook's stack. `RUST_LIB_BACKTRACE` overrides it for `Backtrace::capture`
