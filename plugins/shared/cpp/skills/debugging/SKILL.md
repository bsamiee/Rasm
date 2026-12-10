---
name: debugging
description: "Use when C, C++, or Objective-C misbehaves at run time and its cause is unproven (wrong value, std::expected holding an error, throw, trap, abort, memory error, hang, data race, leak, failure of an optimized build alone), or a crash report needs reading, covering test launches, debug information, stop reasons, exceptions, hardening modes, LLDB values, ODR violations, sanitizers, lifetime warnings, memory debugging, deadlocks, optimized code, and symbolication"
---

# [CPP_DEBUGGING]

Covers native programs and tests on macOS, and on Linux where a line names it. Use `tool:debugging` for method, sessions, hang and crash evidence, and cores, and `swift:debugging` for memory graphs and Instruments traces.

[REFERENCES]:
- [01]-[SANITIZERS](references/sanitizers.md): Sanitizer builds, options, report stops, and lifetime warnings
- [02]-[MEMORY](references/memory.md): Memory errors in a build without sanitizers
- [03]-[THREADS](references/threads.md): Deadlocks, dispatch queues, and attaches
- [04]-[OPTIMIZATION](references/optimization.md): Defects and values of optimized builds
- [05]-[CRASH_REPORTS](references/crash-reports.md): Crash reports and symbolication

## [01]-[LAUNCH]

CTest holds each case's program, arguments, folder, and environment:
1. `ctest --test-dir <build> -N` lists cases. Build any program reported as missing before reading its command
2. Command and properties of one case:

    ```bash
    ctest --test-dir <build> --show-only=json-v1 | jq '.tests[] | select(.name == "<case>") | {command, properties}'
    ```

3. `session` `launch` takes `command` as `program` and `args`, and `WORKING_DIRECTORY` as `cwd`
4. Set `env` from the test preset's `environment` and test `ENVIRONMENT`, then apply `ENVIRONMENT_MODIFICATION` in order

- `next` on a Catch2 `CHECK` or `REQUIRE` line stops on it again, and a breakpoint in the function under test replaces `step_in`
- `DYLD_` variables go in `env`, as macOS strips them from a launch through a system binary (`/usr/bin/env`, `/usr/bin/timeout`)
- Batch LLDB runs `-o` commands at breakpoint stops and `-k` commands at a crash or sanitizer report, and each run ends in `-k quit </dev/null`

## [02]-[DEBUG_INFORMATION]

LLDB on macOS reads matching dSYMs, else objects its debug map names:

| [INDEX] | [READING]                                                       | [NEXT]                                           |
| :-----: | :-------------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `debug map object file "<object>" changed ... since ... linked` | Link again                                       |
|  [02]   | `... containing debug info does not exist`                      | Build again, or write a dSYM while objects exist |
|  [03]   | `symbol file ... does not match any existing module`            | Other link's dSYM, write one of this build       |
|  [04]   | Function breakpoint binds, line breakpoint does not             | Inspect symbol status and source mapping         |
|  [05]   | `no variable information is available`                          | `-gline-tables-only` build, rebuild with `-g`    |

Stale dSYMs beside a program are skipped with no message, and LLDB reads its debug map.

## [03]-[STOP_REASONS]

Launches with no breakpoint stop at a crash, and its stop reason identifies where to investigate:

| [INDEX] | [STOP_REASON]                                                         | [CAUSE]                                                      |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | `libc++: <header>:<line>: libc++ Hardening assertion ... failed: ...` | Precondition of a library call, caller frame selected        |
|  [02]   | `Undefined Behavior Sanitizer: <check> in '<expression>'`             | `-fsanitize-trap`                                            |
|  [03]   | `Bounds check failed: ...`                                            | `-fbounds-safety` of Apple clang, C alone                    |
|  [04]   | `<category>: <message>`, frame 0 `__clang_trap_msg$...`               | `__builtin_verbose_trap`                                     |
|  [05]   | `EXC_BREAKPOINT` in `libsystem_malloc`, `libdispatch`, `libplatform`  | `process status -v` prints `BUG IN CLIENT OF <LIBRARY>: ...` |
|  [06]   | `EXC_BREAKPOINT` in `___forwarding___`                                | Message to a zombie, class and selector on standard error    |
|  [07]   | `signal SIGABRT`, `std::__terminate` among frames                     | Termination, inspect surrounding frames                      |
|  [08]   | `signal SIGABRT`, `__clang_trap_msg$...` among frames                 | `-ftrap-function=abort` build, rows [01], [02], and [04]     |
|  [09]   | `signal SIGABRT`, neither frame                                       | Inspect abort caller and standard error                      |
|  [10]   | `EXC_BAD_ACCESS` in `___chkstk_darwin`                                | Check stack use and repeated frames                          |

## [04]-[EXCEPTIONS]

Frames of an uncaught exception's `SIGABRT` decide where its throw is found:

| [INDEX] | [FRAMES]                                             | [CAUSE]                              | [THROW_LINE]              |
| :-----: | :--------------------------------------------------- | :----------------------------------- | :------------------------ |
|  [01]   | `__cxa_throw` under `std::__terminate`               | No handler on the thread             | First frame with source   |
|  [02]   | `__clang_call_terminate`, then a `noexcept` function | Exception left a `noexcept` function | Unwound, `cpp_throw` stop |
|  [03]   | `__cxa_rethrow`                                      | `throw;` in a handler                | Unwound, `cpp_throw` stop |

`cpp_throw` stops at throws, handled ones included. Use `bt` and select the throwing source frame, then read its typed arguments and locals with `frame variable`. If unrelated throws dominate, set a source breakpoint with a condition on the values that decide the throw.

- For a rethrow, inspect the handler and trace back to the original throw
- `objc_throw` stops take `po $arg1` on the Objective-C runtime's throw frame, which prints the `NSException` description

## [05]-[HARDENING]

`-D_LIBCPP_HARDENING_MODE=<mode>` compiles a mode's checks in, so a mode with no check for a defect stops nothing:

| [INDEX] | [DEFECT]                                                         | [FIRST_MODE]                                                          |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Index, empty `optional`, wrong side of `expected`, `string_view` | `_LIBCPP_HARDENING_MODE_FAST`                                         |
|  [02]   | `std::string` from a null pointer                                | `_LIBCPP_HARDENING_MODE_EXTENSIVE`                                    |
|  [03]   | Comparator without strict weak ordering                          | `_LIBCPP_HARDENING_MODE_DEBUG`                                        |
|  [04]   | Iterator past a `span`, `string`, or `vector`                    | Same modes with `_LIBCPP_ABI_BOUNDED_ITERATORS` and its `_IN_` macros |
|  [05]   | Access after container deallocated storage                       | `-fsanitize=address`                                                  |

`-fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=<semantic>` decides what a failed check does:

| [INDEX] | [SEMANTIC]                                 | [EFFECT]                                     |
| :-----: | :----------------------------------------- | :------------------------------------------- |
|  [01]   | `_LIBCPP_ASSERTION_SEMANTIC_QUICK_ENFORCE` | Trap naming the check, `DEBUG` mode included |
|  [02]   | `_LIBCPP_ASSERTION_SEMANTIC_ENFORCE`       | Reports failure and terminates               |

Continuing after a hardening failure has undefined behavior. Stop at the offending precondition and fix its caller.

## [06]-[VALUES]

Use `references/sanitizers.md` to check a wrong value for memory and arithmetic defects. Repl readings of a value at a stop:

| [INDEX] | [READING]                                               | [MEANING]                     | [NEXT]                                |
| :-----: | :------------------------------------------------------ | :---------------------------- | :------------------------------------ |
|  [01]   | `std::vector` as `size=error:`, broken `std::flat_map`  | Formatter or layout mismatch  | Raw members, matching LLDB and libc++ |
|  [02]   | `Couldn't look up symbols`                              | Unresolved expression symbols | `frame variable` path                 |
|  [03]   | `Ran expression as 'C++14'`, parse error                | DWARF names no later standard | `settings set target.language c++20`  |
|  [04]   | `std::expected` as a type name                          | No summary                    | Raw members and active alternative    |
|  [05]   | `<variable not available>`, `<no location, ...>`        | Optimized code                | `references/optimization.md`          |
|  [06]   | `Can't evaluate ... without a running target`           | Core                          | `frame variable` path                 |
|  [07]   | Member differs between a frame and `up` for one address | Possible ODR violation        | Compare definitions                   |

- `echo _LIBCPP_VERSION | <compiler> <flags> -include version -E -x c++ - | tail -1` prints a translation unit's libc++ release (`230107` is 23.1.7)
- `lldb-dap --version` prints a session's LLDB release, as sessions run the `lldb-dap` on `PATH` before Xcode's
- `frame variable` paths index and dereference without running code (`orders[0].name`, `*unique`), in a core and for uninstantiated members
- If a local has no location at function entry, step to a line where its lifetime begins
- `frame variable -R <container>` prints raw members. Compare reference addresses with live element storage, not allocated capacity
- Expression conditions can fail when inline library functions lack symbols. Use typed locals or data members in their source frame
- Read `std::expected` with `frame variable -R <value>` when a formatter is absent, inspect installed library's discriminator and active member alone

## [07]-[EXPECTED]

To find where a `std::expected` acquired an error, stop where code constructs `std::unexpected` or uses `std::unexpect`:
1. Find instantiated constructors with `image lookup -rn "unexpected.*unexpected"`, then set a breakpoint:

    ```text
    breakpoint set -F "<qualified constructor>"
    ```

2. For inlined constructors and in-place errors, search source with `breakpoint set -A -p "std::unexpect"`
3. Read the backtrace and select the constructing source frame. Step until it constructs the error, then inspect its typed value
4. If unrelated errors dominate, set a source breakpoint with a condition on the domain error's enumerator or members

If the lookup finds no constructor in an optimized build, rebuild its translation unit at `-O0`.

- Optimized builds can merge error and non-error source lines, inspect control flow before attributing an error to a stop
- For errors produced in monadic chains (`and_then`, `transform`), inspect callback frames and the chain's caller

## [08]-[ODR_VIOLATIONS]

Definitions of one class or inline function that violate the one-definition rule can link with no diagnostic. Neither sanitizers nor LTO warnings cover every violation. Signs and proof:
1. Frame 0's file is one unit's copy, called from another unit that defines its own
2. `frame variable <member>` differs between that frame and `up` for one address, while `expression sizeof(<Type>)` prints one value in both
3. `dwarfdump --name <Type> <object> <object>` prints a `DW_AT_byte_size` and `DW_AT_decl_file` per definition, which differ
4. `nm -m <object> <object> | rg '<mangled function>'` prints `weak external` in each, and `-Wl,-map,<file>` names whose copy the linker kept

Repair a shared type or function at its owning definition, including configuration and compile flags that alter it. Give distinct translation-unit-local types internal linkage.
