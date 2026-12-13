---
name: debugging
description: "Use when Rust programs, tests, or proc macros misbehave or fail to compile, covering debug info, panics, values, breakpoints, async tasks, undefined behavior, and optimized builds"
---

# [RUST_DEBUGGING]

Rust programs, test binaries, and code rustc loads stop under CodeLLDB.

- Use `tool:debugging` for the method, sessions, hangs, and crash reports
- Use `rust:testing` for suite runs
- Use `rust:build` for profile settings

[REFERENCES]:
- [01]-[CHECKS](references/checks.md): Unsafe code, FFI, or shared state at fault, or a debug build passing where an optimized one fails
- [02]-[OPTIMIZED](references/optimized.md): Optimized, stripped, or installed binaries reading wrong
- [03]-[COMPILER](references/compiler.md): Compile errors cascading from one site, or build scripts, proc macros, or lint libraries misbehaving

## [01]-[BUILD]

Debug info of a crate decides what a stop reads:

| [INDEX] | [DEBUG]                                   | [STOP_READS]                                     |
| :-----: | :---------------------------------------- | :----------------------------------------------- |
|  [01]   | `true`, `"full"`, or `2`                  | Locals, parameters, and types                    |
|  [02]   | `"limited"`, `1`, or `"line-tables-only"` | Functions, files, and lines, with no `local` row |

- Frames naming `main` in place of `<crate>::main`, and `evaluate` answering `use of undeclared identifier`, mark a crate with no locals
- Dependency, build script, or proc macro lacking locals -> `--config 'profile.<profile>.package.<crate>.debug="full"'` on its Cargo command

Cargo prints each crate's debug level from its unit graph, which compiles nothing, and each program and test binary path where `target-dir`, `build-dir`, and profiles place it:

```bash
cargo build -p <package> --unit-graph -Zunstable-options | jq -r '.units[] | "\(.target.name) \(.profile.debuginfo)"'
cargo build -p <package> --bin <bin> --message-format=json | jq -r 'select(.reason == "compiler-artifact" and .executable != null) | .executable'
cargo nextest list -p <package> --message-format json -E 'test(=<test>)' | jq '."rust-suites"[] | select(any(.testcases[]; ."filter-match".status == "matches")) | {program: ."binary-path", cwd}'
```

## [02]-[SESSIONS]

Programs launch by the path Cargo printed, `cwd` the package folder, and `env` `{"RUST_BACKTRACE": "1"}`, and sessions load std sources and formatters from the installed toolchain whose `rustc -vV` `commit-hash` matches the program's `/rustc/<hash>`:
- Std frames naming no file, or no `Loading Rust formatters from` line naming the build's toolchain -> launch again with `settings` below
- `strings <program> | rg -o -m1 '/rustc/[0-9a-f]{40}'` prints `<hash>`, and `<sysroot>` comes from the toolchain whose `commit-hash` matches

```json
{
  "_adapterSettings": { "scriptConfig": { "lang.rust.sysroot": "<sysroot>" } },
  "sourceMap": { "/rustc/<hash>": "<sysroot>/lib/rustlib/src/rust" }
}
```

Test binaries launch with `program` and `cwd` from the nextest query, and `args` `["--exact", "<test>", "--nocapture"]`:
- `running 0 tests` in output -> `<test>` takes the full name nextest listed
- Failing assertions stop as panics, the test's frame named `<crate>::<module>::<test>`
- Tests reading nextest variables (setup scripts, `NEXTEST_*`) run under nextest's wrapper, which lifts capture and time limits for one test:

```bash
cargo nextest run -p <package> -E 'test(=<test>)' --debugger "rust-lldb --batch -o 'breakpoint set -n rust_panic' -o run -o 'thread backtrace -c 30' --"
```

Wrapper runs print `PASS` or `FAIL` from the debugger's exit code, and the backtrace in output holds the test's outcome.

Attaches take the program's own pid, a child of `cargo` or the test runner that `ps -o pid,ppid,command` lists.

## [03]-[PANICS]

Sessions arm exception filter `rust_panic`:
- Panics stop in `__rustc::rust_panic`, the hook's message already in `output`
- Program's frame is the first `<crate>::` frame below `core::panicking`, indexing, and `assert_failed` frames
- Unwinding continues past the stop into `catch_unwind`, a test harness, or a task runtime, and a returned `Err` never stops
- `breakpoints` `exceptions` `[]` lets a panic unwind to exit code 101
- Non-unwinding panics (`unsafe precondition(s) violated`) print `thread caused non-unwinding panic. aborting.` and stop on `signal SIGABRT`
- Backtraces in output cover the panicking thread alone
- `RUST_BACKTRACE` (`1`, `full`) sets panic output, `RUST_LIB_BACKTRACE` overrides it for `Backtrace::capture`, and each process reads both once

Objective-C exceptions abort a Rust program with `fatal runtime error: Rust cannot catch foreign exceptions, aborting` and no Rust frame naming them. Launches with `function` `objc_exception_throw` stop at the throw, where `repl` `po $arg1` prints the exception's reason, frame 1 its method, and a `<crate>::` frame below its caller.

## [04]-[VALUES]

Locals print through the toolchain's formatters, `size=<n>` for collections, `strong=<n>, weak=<n>` for `Rc` and `Arc`, and an enum's variant name before its payload (`Some(<value>)`). Reads past a summary take these calls:
- `read` `value` opens `[<index>]` entries, `[raw]` layout, and a smart pointer's child `value`, where `*<rc>` answers `<error: invalid value object>`
- Enum payloads and tuples open as children `0`, `1`, and `evaluate` `/py $<local>[0][0]` reaches nested ones
- `evaluate` takes CodeLLDB's simple expressions: paths, fields, indexing (`names[1]`), arithmetic, comparisons
- Simple expressions answer `Syntax error` to method calls and `Attribute '<name>' is not defined` to names no field holds
- `/nat <expression>` runs LLDB's C++ evaluator over fields and casts, and Rust syntax beyond them fails
- `repl` `?<expression>` runs one CodeLLDB expression beside LLDB commands
- Breakpoint conditions and logpoint `{<expression>}` holes take simple expressions, and logpoint text arrives as `[console]` output
- `step_out` answers the returned value as `local [return value]`

## [05]-[BREAKPOINTS]

Rust names and lines bind as frames print them:
- Function breakpoints take a frame's path: `<crate>::<module>::<fn>`, or an instantiation (`<crate>::<fn>::<u32>`)
- Function breakpoint `pending` with `Resolved locations: 0` -> `/re ^<crate>::<fn>`, which binds every instantiation and closure of the function
- `main` binds the C entry point first, and `<crate>::main` binds the Rust one alone
- Macro lines (`println!`, `format!`, `vec!`) bind a location per expansion part and stop at each, and `next` leaves the line
- `async fn` lines stop where a caller builds the future, and body statements stop when a task polls it
- `step_in` skips `std`, `core`, and `alloc` frames until `repl` `settings set target.process.thread.step-avoid-regexp ''` clears CodeLLDB's filter

## [06]-[ASYNC]

Async code runs as futures a runtime polls:
- Stops after an `.await` land in `<crate>::<fn>::{closure#0}` on a runtime worker thread, with locals kept across the await and `_task_context`
- Frames below are the runtime's poll chain (`tokio::runtime::task::harness::poll_future`), and the program's frames are the top ones of one thread
- Suspended tasks hold no frame on any thread and resume on any worker, and a breakpoint after the `.await` replaces a step over it
- Tokio's `Handle::dump` lists each spawned task with its await chain, and tasks a `FuturesUnordered` or `LocalSet` polls can be missing
- Programs await `Handle::dump` inside the dumped runtime under `tokio::time::timeout`, as a worker blocked past 250 ms leaves it pending
- `Handle::dump` builds on Linux with `--cfg tokio_unstable`, tokio feature `taskdump`, and `split-debuginfo = "off"`
