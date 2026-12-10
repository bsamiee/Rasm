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

LLDB on macOS reads `<program>.dSYM` beside a program, else objects its debug map names, and prints a missing or changed object at `frame variable` and in a module's symbol status alone:

| [INDEX] | [READING]                                                       | [NEXT]                                           |
| :-----: | :-------------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `debug map object file "<object>" changed ... since ... linked` | Link again                                       |
|  [02]   | `... containing debug info does not exist`                      | Build again, or write a dSYM while objects exist |
|  [03]   | `symbol file ... does not match any existing module`            | Other link's dSYM, write one of this build       |
|  [04]   | Function breakpoint binds, line breakpoint does not             | `frame variable`, which prints row [01] or [02]  |
|  [05]   | `no variable information is available`                          | `-gline-tables-only` build, rebuild with `-g`    |

Stale dSYMs beside a program are skipped with no message, and LLDB reads its debug map.

## [03]-[STOP_REASONS]

Launches with no breakpoint stop at a crash, and its stop reason names the cause:

| [INDEX] | [STOP_REASON]                                                         | [CAUSE]                                                      |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | `libc++: <header>:<line>: libc++ Hardening assertion ... failed: ...` | Precondition of a library call, caller frame selected        |
|  [02]   | `Undefined Behavior Sanitizer: <check> in '<expression>'`             | `-fsanitize-trap`                                            |
|  [03]   | `Bounds check failed: ...`                                            | `-fbounds-safety` of Apple clang, C alone                    |
|  [04]   | `<category>: <message>`, frame 0 `__clang_trap_msg$...`               | `__builtin_verbose_trap`                                     |
|  [05]   | `EXC_BREAKPOINT` in `libsystem_malloc`, `libdispatch`, `libplatform`  | `process status -v` prints `BUG IN CLIENT OF <LIBRARY>: ...` |
|  [06]   | `EXC_BREAKPOINT` in `___forwarding___`                                | Message to a zombie, class and selector on standard error    |
|  [07]   | `signal SIGABRT`, `std::__terminate` among frames                     | Uncaught exception, `[04]`                                   |
|  [08]   | `signal SIGABRT`, `__clang_trap_msg$...` among frames                 | `-ftrap-function=abort` build, rows [01], [02], and [04]     |
|  [09]   | `signal SIGABRT`, neither frame                                       | `assert` or libc++ `DEBUG` mode, message on standard error   |
|  [10]   | `EXC_BAD_ACCESS` in `___chkstk_darwin`                                | Stack overflow, frame 1 the recursion                        |

## [04]-[EXCEPTIONS]

Frames of an uncaught exception's `SIGABRT` decide where its throw is found:

| [INDEX] | [FRAMES]                                             | [CAUSE]                              | [THROW_LINE]              |
| :-----: | :--------------------------------------------------- | :----------------------------------- | :------------------------ |
|  [01]   | `__cxa_throw` under `std::__terminate`               | No handler on the thread             | First frame with source   |
|  [02]   | `__clang_call_terminate`, then a `noexcept` function | Exception left a `noexcept` function | Unwound, `cpp_throw` stop |
|  [03]   | `__cxa_rethrow`                                      | `throw;` in a handler                | Unwound, `cpp_throw` stop |

`cpp_throw` filters stop at each throw, handled ones included, until a condition names the type and message:

```json
{
    "filter": "cpp_throw",
    "condition": "(int)strcmp(*(char**)($arg2+8),\"<mangled type>\")==0 && (int)strcmp(((const char*(*)(void*))(*(void***)$arg1)[2])((void*)$arg1),\"<what>\")==0"
}
```

- Frame 0 is `__cxa_throw`, `$arg1` the thrown object, `$arg2` its `std::type_info`, and frame 1 the `throw`
- `what()` is called through slot 2 of the object's vtable, as casts to `std::exception` fail where no code of the program names it
- Type tests run first, as an object of another type can lack a vtable
- `*(char**)($arg2+8)` printed at one unconditioned stop gives the mangled type (`5FaultIiE`), and `c++filt -t` reads it back
- `objc_throw` stops take `po $arg1`, which prints the `NSException` reason

## [05]-[HARDENING]

`-D_LIBCPP_HARDENING_MODE=<mode>` compiles a mode's checks in, so a mode with no check for a defect stops nothing:

| [INDEX] | [DEFECT]                                                         | [FIRST_MODE]                                                          |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Index, empty `optional`, wrong side of `expected`, `string_view` | `_LIBCPP_HARDENING_MODE_FAST`                                         |
|  [02]   | `std::string` from a null pointer                                | `_LIBCPP_HARDENING_MODE_EXTENSIVE`                                    |
|  [03]   | Comparator without strict weak ordering                          | `_LIBCPP_HARDENING_MODE_DEBUG`                                        |
|  [04]   | Iterator past a `span`, `string`, or `vector`                    | Same modes with `_LIBCPP_ABI_BOUNDED_ITERATORS` and its `_IN_` macros |
|  [05]   | Iterator or reference a container invalidated                    | No mode, `-fsanitize=address`                                         |

`-fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=<semantic>` decides what a failed check does:

| [INDEX] | [SEMANTIC]                                 | [EFFECT]                                                   |
| :-----: | :----------------------------------------- | :--------------------------------------------------------- |
|  [01]   | `_LIBCPP_ASSERTION_SEMANTIC_QUICK_ENFORCE` | Trap naming the check, `DEBUG` mode included               |
|  [02]   | `_LIBCPP_ASSERTION_SEMANTIC_OBSERVE`       | Message per failed check, so one run lists every violation |

## [06]-[VALUES]

Wrong values a program computes take an `address` and `undefined` build under the `ASAN_OPTIONS` rows of `references/sanitizers.md` first, as memory errors and overflow write them with no stop. Repl readings of a value at a stop:

| [INDEX] | [READING]                                               | [MEANING]                        | [NEXT]                                  |
| :-----: | :------------------------------------------------------ | :------------------------------- | :-------------------------------------- |
|  [01]   | `std::vector` as `size=error:`, broken `std::flat_map`  | LLDB older than libc++           | LLDB of libc++'s major release or newer |
|  [02]   | `Couldn't look up symbols`                              | Member never instantiated        | `frame variable` path                   |
|  [03]   | `Ran expression as 'C++14'`, parse error                | DWARF names no later standard    | `settings set target.language c++20`    |
|  [04]   | `std::expected` as a type name                          | No summary                       | Summary below                           |
|  [05]   | `<variable not available>`, `<no location, ...>`        | Optimized code                   | `references/optimization.md`            |
|  [06]   | `Can't evaluate ... without a running target`           | Core                             | `frame variable` path                   |
|  [07]   | Member differs between a frame and `up` for one address | Definitions differ between units | `[08]`                                  |

- `echo _LIBCPP_VERSION | <compiler> <flags> -include version -E -x c++ - | tail -1` prints a translation unit's libc++ release (`230107` is 23.1.7)
- `lldb-dap --version` prints a session's LLDB release, as sessions run the `lldb-dap` on `PATH` before Xcode's
- Newer LLDB reads an older libc++, and Xcode's LLDB reads Xcode's libc++ alone
- `frame variable` paths index and dereference without running code (`orders[0].name`, `*unique`), in a core and for uninstantiated members
- `undefined` builds stop at a lambda or member function's first line before `this` is stored, so read it after `thread until -a` passes its `stur x0`
- `frame variable -R <container>` prints raw members (`__begin_`, `__cap_`), so a reference outside that range points into a freed buffer
- Conditions on a `std::string` with `==`, `.size()`, `[]`, or `.find()` stop at every hit with an error, and `.compare("<text>") == 0` runs
- Conditions on members of a trivial type run everywhere
- `target.import-std-module` stays off, as it fails LLVM's expressions and returns wrong values from Xcode's

Summary and children of `std::expected` for one session:

```text
type summary add -e -x "^std::(__[0-9]+::)?expected<" --summary-string "has_value=${var.__repr_.__v.__has_val_}"
type filter add -x "^std::(__[0-9]+::)?expected<" --child __repr_.__v.__union_.__v.__val_ --child __repr_.__v.__union_.__v.__unex_
```

Both children print, and `has_value` names the live one.

## [07]-[EXPECTED]

Errors a `std::expected` holds show where they are read, so a stop where each is created finds its line:
1. Repl command stops twice per `std::unexpected` created, and frame 1 of the first stop is its creating line:

    ```text
    breakpoint set -r "^std::(__[0-9]+::)?unexpected<<Error>>::unexpected" -c "__error.<member> == <value>"
    ```

2. `breakpoint set -A -p "std::unexpect(ed)?[ {(,]"` binds each line naming `std::unexpected` or `std::unexpect`, in-place construction included
3. Stops of step 2 come where the line's code runs, its `if` test included, so `next` shows whether an error is taken
4. `no locations (pending)` at step 1 -> use `image lookup -rn "unexpected.*unexpected"` to find the qualified type

If the lookup finds no constructor in an optimized build, rebuild its translation unit at `-O0`.

- In optimized code, step 2 stops on every pass at lines merged with the error's line (loop heads, function end), so a stop finds the function alone
- Errors in a monadic chain (`and_then`, `transform`) stop with frame 1 the callback, and `bt` lists the chain's line above libc++ frames
- Conditions compare `__error` to an enumerator (`__error == Fault::Range`) or read its members, as step 1 does

## [08]-[ODR_VIOLATIONS]

Definitions of one class or inline function that differ between translation units link with no diagnostic, and no sanitizer or `-flto -Wodr` reports them. Signs and proof:
1. Frame 0's file is one unit's copy, called from another unit that defines its own
2. `frame variable <member>` differs between that frame and `up` for one address, while `expression sizeof(<Type>)` prints one value in both
3. `dwarfdump --name <Type> <object> <object>` prints a `DW_AT_byte_size` and `DW_AT_decl_file` per definition, which differ
4. `nm -m <object> <object> | rg '<mangled function>'` prints `weak external` in each, and `-Wl,-map,<file>` names whose copy the linker kept

Repairs rename one type, or move it into an unnamed namespace, as compiler and link order decide which copy runs.
