---
name: debugging
description: "Use when debugging a Rust program, test, or proc macro at runtime, covering debug info profiles, CodeLLDB sessions, panic and abort stops, values and expressions, breakpoints on Rust names, async tasks, undefined behavior checks, and optimized builds"
---

# [RUST_DEBUGGING]

Covers Rust programs, test binaries, and code rustc loads, under CodeLLDB with rustc's formatters. Use `tool:debugging` for the method, sessions, stepping, detach, hangs, and crash reports. Use `rust:testing` for test runs.

[REFERENCES]:
- [01]-[CHECKS](references/checks.md): Miri, sanitizers, and checked std over undefined behavior, memory errors, and races
- [02]-[OPTIMIZED](references/optimized.md): Stops, symbols, and panic records of optimized, stripped, and installed binaries
- [03]-[COMPILER](references/compiler.md): Build scripts, proc macros, and lint libraries Cargo and rustc run

## [01]-[BUILD]

Debug info of a profile decides what a stop reads:

| [INDEX] | [PROFILE]                         | [STOP_READS]                                 |
| :-----: | :-------------------------------- | :------------------------------------------- |
|  [01]   | `dev`, `test` under nightly Cargo | Files and lines, no locals or types          |
|  [02]   | `dev`, `test` under stable Cargo  | Locals, parameters, and types                |
|  [03]   | `debug`                           | Locals, parameters, and types                |
|  [04]   | `release`                         | Symbols alone, see `references/optimized.md` |

Built-in profile `debug` inherits `dev` with `debug = true` and writes into `dev`'s folder, so `target/debug/<bin>` is whichever profile built last:
- `cargo build --profile debug` builds it once, and `build.profile = "debug"` in `.cargo/config.toml` makes `cargo build` and `cargo test` take it
- `cargo nextest` takes it as `--cargo-profile debug`, as its own `--profile` names a nextest profile

Program and test binary paths come from Cargo, as `target-dir`, build-dir layouts, and profiles move them:

```bash
cargo build --profile debug -p <package> --bin <bin> --message-format=json | jq -r 'select(.reason == "compiler-artifact" and .executable != null) | .executable'
cargo nextest list --cargo-profile debug -p <package> --message-format json -E 'test(=<test>)' | jq -r '."rust-suites"[] | select(any(.testcases[]; ."filter-match".status == "matches")) | "\(."binary-path") \(.cwd)"'
```

Stops of a build without variable info read alike: frames named without their crate path (`main` in place of `<crate>::main`), no `local` row, and `evaluate` answering `Expression evaluation in Rust not supported` with `use of undeclared identifier`. Rebuild under `debug` and launch again.

## [02]-[ROUTES]

| [INDEX] | [QUESTION]                                                  | [ROUTE]                        |
| :-----: | :---------------------------------------------------------- | :----------------------------- |
|  [01]   | Why a program takes a path or holds a value                 | Launch `[03]`                  |
|  [02]   | Why one test fails or hangs                                 | Test binary `[03]`             |
|  [03]   | What a running program does                                 | Attach `[03]`                  |
|  [04]   | Where a panic or abort starts                               | Launch, stop of `[04]`         |
|  [05]   | What `Rust cannot catch foreign exceptions, aborting` hides | Objective-C throw `[04]`       |
|  [06]   | Which task waits, or why a task never resumes               | Async `[07]`                   |
|  [07]   | Whether unsafe code or shared state is at fault             | Read `references/checks.md`    |
|  [08]   | Why an optimized or installed build reads wrong             | Read `references/optimized.md` |
|  [09]   | Why a build script, proc macro, or lint library misbehaves  | Read `references/compiler.md`  |

## [03]-[SESSIONS]

Launch of a program, a breakpoint on a statement of its source:

```text
session {"action": "launch", "language": "rust", "program": "<program>", "args": ["<arg>"], "cwd": "<package folder>", "env": {"RUST_BACKTRACE": "1"}, "breakpoints": [{"file": "<absolute path>.rs", "statement": "<line text>"}]}
```

- Output line `Loading Rust formatters from <sysroot>/lib/rustlib/etc` names the toolchain that prints values
- Server finds `codelldb` and `rustc` on the PATH of the project environment `cwd` gives
- Std frames read source through a map from `/rustc/<hash>` of the found `rustc` to its `rust-src`
- `stale build: <file> newer than <program>` -> a breakpoint's file changed after the build, rebuild with the `[01]` command
- `not an object file` -> `program` names a source file, launch the executable Cargo printed

Test binaries take the `binary-path` and `cwd` nextest listed:

```text
session {"action": "launch", "language": "rust", "program": "<binary-path>", "args": ["--exact", "<test>", "--nocapture"], "cwd": "<cwd>"}
```

- Output prints `running 1 test`, and `running 0 tests` -> pass the name nextest listed
- Failing assertions stop at `rust_panic`, the test's frame named `<crate>::<module>::<test>`, and output holds `left:` and `right:`
- Tests reading nextest variables (setup scripts, `NEXTEST_*`) run under nextest's wrapper, as it lifts capture and time limits for one test:

```bash
cargo nextest run --cargo-profile debug -p <package> -E 'test(=<test>)' --debugger "rust-lldb --batch -o 'breakpoint set -n rust_panic' -o run -o 'thread backtrace -c 30' -o 'frame variable' --"
```

`PASS` or `FAIL` there reports the debugger's exit, never the test's.

Attach to a running program by its own pid, never `cargo` or a runner parent, read by `ps -o pid,ppid,command -p <pid>`:

```text
session {"action": "attach", "language": "rust", "pid": <pid>}
```

Attach leaves the program running, and `resume {"action": "pause"}` stops it with system frames above the program's.

## [04]-[PANICS]

Sessions arm exception filter `rust_panic` (`breakpoints {}` lists `exceptions: rust_panic`):
- Panics stop in `__rustc::rust_panic`, the hook's message already in `output`
- Program's frame is the first `<crate>::` frame below `core::panicking`, indexing, and `assert_failed` frames
- `read {"of": "frames", "start": 5}` lists frames past the first five
- Unwinding continues past the stop into `catch_unwind`, a test harness, or a task runtime, and a returned `Err` never stops
- `breakpoints {"exceptions": []}` lets a panic unwind to exit code 101
- Non-unwinding panics (`unsafe precondition(s) violated`) print `thread caused non-unwinding panic. aborting.` and stop on `signal SIGABRT`
- Backtraces in output cover the panicking thread, and `read {"of": "threads"}` lists other threads
- `RUST_BACKTRACE` (`1`, `full`) governs panic output, `RUST_LIB_BACKTRACE` overrides it for `Backtrace::capture`, and each process reads them once

Objective-C exceptions abort a Rust program with `fatal runtime error: Rust cannot catch foreign exceptions, aborting` and no Rust frame naming them. Launch with `"functions": [{"name": "objc_exception_throw"}]`, then at the stop:

```text
evaluate {"expression": "po $x0", "context": "repl"}
```

Output prints the exception's reason (`$rdi` on x86_64), frame 1 names its method, and a `<crate>::` frame below called it.

## [05]-[VALUES]

Locals print through rustc's formatters: `size=<n>` for collections, `strong=<n>, weak=<n>` for `Rc` and `Arc`, `Some(<value>)` and `<Variant>(<fields>)` for enums. Reads past a summary take these calls:
- `read {"of": "value", "reference": <ref>}` opens one: `[<index>]` entries of a collection, child `value` of a smart pointer, `[raw]` its own layout
- `evaluate` takes CodeLLDB's simple expressions: paths, fields, tuple fields (`note.0` inside `Some`), indexing (`names[1]`), arithmetic, comparisons
- Method calls answer `Syntax error`, members `Attribute '<name>' is not defined`, and `*<rc>` `<error: invalid value object>`
- `/nat <expression>` runs LLDB's C++ evaluator over fields and casts, and Rust syntax beyond them fails
- Breakpoint conditions and logpoint `{<expression>}` holes take simple expressions, and logpoint text arrives as `[console]` output
- `resume {"action": "step_out"}` answers the returned value as `local [return value]`

Console commands run under `"context": "repl"` as LLDB commands (`frame variable <path>`, `memory read`, `image lookup`), and `?<expression>` evaluates one. Command text arrives as `output: [console]` lines beside an empty `result`, and lines a slow command prints arrive with the next answer or through `read {"of": "output", "since": <n>}`.

## [06]-[BREAKPOINTS]

Rust names and lines bind as frames print them:
- Function breakpoints take a frame's path: `<crate>::<module>::<fn>`, or an instantiation (`<crate>::<fn>::<u32>`)
- `/re ^<crate>::<fn>` binds every instantiation and closure of a function
- `main` binds the C entry point first, and `<crate>::main` binds the Rust one alone
- Macro lines (`println!`, `format!`, `vec!`) bind a location per expansion part and stop at each, and `resume {"action": "next"}` leaves the line
- `async fn` lines stop where a caller builds the future, and body statements stop when a task polls it
- `step_in` skips `std`, `core`, and `alloc` frames, as CodeLLDB sets `target.process.thread.step-avoid-regexp`
- `evaluate {"expression": "settings set target.process.thread.step-avoid-regexp ''", "context": "repl"}` lets `step_in` enter them

## [07]-[ASYNC]

Async code runs as futures a runtime polls:
- Stops after an `.await` land in `<crate>::<fn>::{closure#0}` on a runtime worker thread, with locals kept across the await and `_task_context`
- Frames below are the runtime's poll chain (`tokio::runtime::task::harness::poll_future`), so read top frames of one thread
- Suspended tasks hold no frame on any thread and resume on any worker, so a breakpoint after the `.await` replaces a step over it
- Tokio's `Handle::dump`, awaited inside its runtime under `tokio::time::timeout`, lists every task with its await chain for the program to print
- `Handle::dump` exists on Linux in builds with `--cfg tokio_unstable`, tokio feature `taskdump`, and `split-debuginfo = "off"`

## [08]-[BRANCHES]

- `missing: codelldb` -> install CodeLLDB's adapter on the PATH of the project environment `cwd` gives
- Formatter line names another toolchain, or `Could not find LLDB data formatters` -> launch again under the program's toolchain
    - `"settings": {"_adapterSettings": {"scriptConfig": {"lang": {"rust": {"toolchain": "<toolchain>"}}}}}`
- Std frames read `external, no source` -> another `rustc` built the program, `strings <program> | rg -o -m1 '/rustc/[0-9a-f]{40}'` names its hash
    - Launch again with `"settings": {"sourceMap": {"/rustc/<hash>": "<sysroot of that toolchain>/lib/rustlib/src/rust"}}`
- Function breakpoint `pending` with `Resolved locations: 0` -> name differs from the printed path, take the `/re` form
- Dependency frames read `external, no source` -> `[profile.<profile>.package.<crate>] debug = "full"`, rebuild
- Debug build behaves and optimized build does not -> read `references/checks.md` before blaming the optimizer

## [09]-[PROOF]

1. Rebuild under the same profile, then call `session {"action": "restart"}`, as restart keeps every breakpoint
2. `cargo nextest run -p <package> -E 'test(=<test>)'` passes outside the debugger
3. Fixes of undefined behavior pass the check of `references/checks.md` that found it
