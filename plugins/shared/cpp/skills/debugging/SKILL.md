---
name: debugging
description: "Use when C, C++, or Objective-C misbehaves at run time and its cause is unproven (wrong value, failing test case, throw, trap, sanitizer report, crash core), covering build facts, test launches, value reads under lldb-dap, exception and trap stops, dSYMs, core files, attaches, and sanitizer builds"
---

# [CPP_DEBUGGING]

Covers native programs and tests built from C, C++, and Objective-C, stopped through the `debugger` server's `cpp` language, which drives LLVM's `lldb-dap`. Use `tool:debugging` for sessions, breakpoint states, stops, detach, crash reports, and the method a defect takes. Use `cpp:coding` for the fix.

[REFERENCES]:
- [01]-[SANITIZERS](references/sanitizers.md): Sanitizer sets per build, the stop and report each leaves, runtime options, and symbolizers

## [01]-[GATE]

Facts read before a session, in order:
1. Compile command of the unit under suspicion:

    ```bash
    jq -r '.[] | select(.file | endswith("<unit>")) | .command // (.arguments | join(" "))' <build>/compile_commands.json
    ```

    - `-g` and `-O0` -> next fact
    - `-g` with `-O1` or higher -> frames read `[opt]` and locals `<unavailable>`, so build at `-O0` or stop at function entry
    - No `-g` -> no line breakpoint binds, build a configuration with `-g`
    - `-ffile-prefix-map=<root>=.` -> debug info names paths relative to `<root>`, mapped by `[03]`
    - No output -> build folder of another configuration, or a generator that wrote no database (`CMAKE_EXPORT_COMPILE_COMMANDS`)

2. Standard library release of the unit, through its compiler and flags:

    ```bash
    printf '#include <version>\n_LIBCPP_VERSION\n' | <compiler> <flags> -E -x c++ - | tail -1
    ```

    `230106` is libc++ 23.1.6, and `_LIBCPP_VERSION` printed back names another standard library.

3. Engine release, as the `cpp` language runs the first `lldb-dap` on the PATH of the program's folder and the client's project:

    ```bash
    cd <program folder> && lldb-dap --version
    ```

    - Major at or above libc++'s -> container summaries hold, an older libc++ included
    - Major below libc++'s -> `std::vector` reads `size=error:` or `size=0` with no error, so put a newer `lldb-dap` on the project's PATH
    - Answer `missing: lldb-dap on the PATH` -> same, as `xcrun --find lldb-dap` names an Xcode copy no PATH holds

## [02]-[ROUTES]

| [INDEX] | [QUESTION]                                        | [ROUTE]                                          |
| :-----: | :------------------------------------------------ | :----------------------------------------------- |
|  [01]   | Wrong value or path in one test case              | Launch the case by `[03]`, read values by `[04]` |
|  [02]   | Value reads empty, wrong, or as a type name alone | `[04]` before any other step                     |
|  [03]   | C++ or Objective-C exception                      | Exception filter of `[05]`                       |
|  [04]   | Trap, abort, or uncaught throw                    | Launch with no breakpoint, read `[05]`           |
|  [05]   | Memory error, undefined behavior, race, leak      | `references/sanitizers.md`                       |
|  [06]   | Fails optimized, passes at `-O0`                  | Optimized build at `-g`, `functions` stop        |
|  [07]   | Frames of the program's own code without source   | Debug info by `[06]`                             |
|  [08]   | Process died, or a state to keep                  | Core file by `[07]`                              |
|  [09]   | Process already running                           | Attach by `[08]`                                 |

## [03]-[LAUNCH]

CTest holds each case's program, arguments, folder, and environment, and that program runs under the server in place of `ctest`:
1. Build through the project's own build command
2. `ctest --test-dir <build> -N` lists the cases
    - No case where `catch_discover_tests` or `gtest_discover_tests` runs in `PRE_TEST` mode -> build the program, then list again
3. Command and properties of one case:

    ```bash
    ctest --test-dir <build> --show-only=json-v1 | jq '.tests[] | select(.name == "<case>") | {command, properties}'
    ```

    - `command` names a program of the build -> first element is `program`, the rest `args`, each element passed whole
    - No `command` -> program not built yet, step 1
    - `command` names `cmake` or `ctest` -> case configures or builds a project, and its product is debugged apart
    - `WORKING_DIRECTORY` -> `cwd`, each `ENVIRONMENT` entry `<name>=<value>` -> one `env` key

4. `environment` of the test preset and each preset it inherits -> more `env` keys, as the JSON lists none of them
5. `session`, with each breakpoint in a source's absolute path:

    ```json
    {"action": "launch", "language": "cpp", "program": "<program>", "args": ["<case>"], "cwd": "<folder>", "env": {"<name>": "<value>"}, "breakpoints": [{"file": "<source>", "statement": "<line text>"}], "wait_seconds": 60}
    ```

    - `stopped, breakpoint` -> read values by `[04]`
    - `stale build: <source> newer than <program>` -> step 1
    - `not an object file` -> `program` names a source or script, give the program its build writes
    - Program ends with no stop -> line holds no code, or objects changed, moved, or deleted after the link (`[06]`)

Launch facts:
- Stale refusals compare the program with files of line breakpoints alone, so a header edited behind a `functions` stop passes unchecked
- Catch2 runs one case named as an argument (`<program> --list-tests` lists names), GoogleTest one `--gtest_filter=<suite>.<case>`
- Catch2 `CHECK` and `REQUIRE` lines bind 2 locations, so a step from the first stops on the same line, and `step_in` enters Catch2's own code first
- Calls under test take a stop inside them, by `functions` `[{"name": "<function>"}]` or a line of their body, in place of a step from an assertion
- Paths relative to `<root>` resolve against the client's git root, and another root takes `"settings": {"sourceMap": [[".", "<root>"]]}`
- Wrong source maps read every frame as `external, no source`
- `settings` keys reach `lldb-dap`: `initCommands` run before the target exists, `preRunCommands` before the launch, `launchCommands` in its place

## [04]-[VALUES]

`evaluate` runs a C++ or Objective-C expression in a frame, and `context` `repl` runs an LLDB command in LLDB's selected frame:

| [INDEX] | [READING]                                             | [MEANING]                       | [NEXT]                                       |
| :-----: | :---------------------------------------------------- | :------------------------------ | :------------------------------------------- |
|  [01]   | `size=error:`, or `size=0` beside a nonzero `.size()` | Engine older than libc++        | Engine by `[01]`, launch again               |
|  [02]   | `Couldn't look up symbols`                            | Member never instantiated       | Repl `frame variable --raw-output <name>`    |
|  [03]   | `std::expected` shown by its type name                | No summary in LLDB              | `__repr_` members                            |
|  [04]   | Parse error after `Ran expression as 'C++14'`         | DWARF 5 names no later standard | Repl `expression -l c++20 -- <expression>`   |
|  [05]   | `use of undeclared identifier` for a caller's local   | Expression ran in frame 0       | `frame` `<n>`, repl `frame select <n>` first |
|  [06]   | Implausible local                                     | Declaration not run yet         | `next` past it, read again                   |
|  [07]   | `<unavailable>` locals, `[opt]` frames                | Optimized unit                  | Stop at function entry, or build at `-O0`    |
|  [08]   | `Can't evaluate ... without a running target`         | Core file, no calls run         | Summaries and raw members                    |
|  [09]   | `refused: set-expression undeclared`                  | `lldb-dap` sets variables alone | `value` with a scope `reference`             |

Value facts:
- Conclusions rest on 2 reads of one value: a summary beside `.size()`, or a summary beside its raw members
- `std::expected` `<name>` holds `<name>.__repr_.__v.__has_val_`, then `<name>.__repr_.__v.__union_.__v.__val_` or `.__unex_` by that flag
- One repl line gives every `std::expected` of a session a summary:

    ```text
    type summary add -x '^std::(__1::)?expected<' --summary-string 'has_value=${var.__repr_.__v.__has_val_}'
    ```

- `hit` takes an integer alone: `"3"` stops at the third hit and every later one, and another form stops at every hit
- `log` prints its `{<expression>}` values as `[console]` output lines with no stop
- Repl `watchpoint set variable <name>` stops as `data breakpoint` at the next write, and `watchpoint delete` removes it
- Repl `image lookup -n <function>` names the binary, file, and line holding a symbol
- Locals take a new value through `value` with `reference` of the `Locals` scope `read {"of": "scopes"}` lists, or repl `expression <name> = <value>`

## [05]-[EXCEPTIONS_AND_TRAPS]

Exception filters are `cpp_throw`, `cpp_catch`, `objc_throw`, and `objc_catch`, none armed by default, set through `exceptions` of `session` or `breakpoints`:
- Uncaught C++ throw with no filter -> `signal SIGABRT` naming `terminating due to uncaught exception of type <type>: <what>`, and the first frame with source past the external run is the `throw`
- `cpp_throw` -> stop in `__cxa_throw` at every throw, caught ones included, with frame 1 the `throw` line
- `objc_throw` -> stop naming the `NSException` reason, the first frame with source the sending line
- Uncaught Objective-C exception with no filter -> `signal SIGABRT` naming the reason, `trace:` rows listing the throw stack

Traps stop with their own text and need no breakpoint:
- `__builtin_verbose_trap("<category>", "<message>")` -> `exception, <category>: <message>`, frame 0 `__clang_trap_msg$<category>$<message>`, frame 1 the trapping line
- Hardened libc++ -> `exception, libc++: <header>:<line>: libc++ Hardening assertion <condition> failed: <message>`, and the first frame past the library's headers is the call breaking its contract

## [06]-[DEBUG_INFO]

Debug info reaches LLDB on macOS from one of 2 places:
- `<program>.dSYM` beside the program, written by a one-step `clang++ -g` compile and link, or by `dsymutil <program>` from the objects
- Objects the debug map names, left by a separate compile and link (CMake, Ninja, Make) and listed by `nm -ap <program> | rg ' OSO '`

Readings:
- Program's `read {"of": "modules"}` row names `<program>.dSYM/Contents/Resources/DWARF/<program>` -> dSYM, its own path -> debug map
- `debug map object file "<object>" changed ... since this executable was linked` in output -> link again
- `stop: unread`, naming `debug map object file ... does not exist` -> objects moved or deleted, so build again or write a dSYM
- No message and no stop -> object missing, read the debug map's list

Commands:
- `clang++ -print-prog-name=dsymutil` names the compiler's own `dsymutil`
- `xcrun dwarfdump --uuid <program> <program>.dSYM` prints one UUID twice when the bundle belongs to the program
- Bundles held apart -> `"settings": {"preRunCommands": ["target symbols add <bundle>.dSYM"]}`, or repl `target symbols add <bundle>.dSYM` at a stop

## [07]-[CORES]

Cores come from a stop or a crash:
- Stop: repl `process save-core -s modified-memory <file>` writes the live process in megabytes
- Crash on macOS: a core lands only for a program signed with `com.apple.security.get-task-allow`, run under `ulimit -c unlimited`, in a `/cores` the user can write
- `codesign -f -s - --entitlements <plist> <program>` signs it ad hoc, `<plist>` holding `com.apple.security.get-task-allow` as `true`
- Crash cores on macOS hold all memory, gigabytes each
- Crash on Linux: `coredumpctl dump <pid> -o <file>` writes systemd's copy, and a sanitizer report leaves one under the options of `references/sanitizers.md`

Cores load through a launch that stops on entry:

```json
{"action": "launch", "language": "cpp", "program": "<program>", "stop_on_entry": true, "settings": {"launchCommands": ["target create --core <core> <program>"]}, "wait_seconds": 120}
```

- `stopped, entry` -> frames and locals of the stopped thread, repl `thread backtrace all` for every thread
- `mach-o-core does not support resuming processes` -> `stop_on_entry` absent
- Program and dSYM are the build that wrote the core, one UUID by `[06]`

## [08]-[ATTACH]

`session` `attach` takes `pid`, and an attach interrupts the system call each thread blocks in:
- Blocked `read` returns `-1` with `errno` `EINTR` once the attach completes, and other blocking calls can too
- Programs treating `EINTR` as an error or end of input fail or exit at the attach -> launch under the server, or retry the call on `EINTR`

## [09]-[PROOF]

Fixes are proven in order:
1. Rebuild, launch again with the same breakpoints, and read the value at the same stop by 2 reads of `[04]`
2. Same case through `ctest --test-dir <build> -R '^<case>$'`, or `ctest --preset <preset> -R '^<case>$'` with its environment
3. Covering tests, then the program or host entry point
