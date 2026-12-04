---
name: debugging
description: "Use when C, C++, or Objective-C misbehaves at run time and its cause is unproven (wrong value, refused std::expected, throw, trap, abort, memory error, hang, data race, leak, failure of an optimized build alone), or a crash report needs reading, covering LLDB values and stops, hardening traps, debug information, sanitizers, lifetime warnings, memory debugging, deadlocks, optimized code, and symbolication"
---

# [CPP_DEBUGGING]

Covers native programs and tests on macOS, and Linux where a line names it. Use `tool:debugging` for method, sessions, hang and crash evidence, and cores, and `swift:debugging` for memory graphs and Instruments traces.

[REFERENCES]:
- [01]-[SANITIZERS](references/sanitizers.md): Sanitizers and lifetime warnings
- [02]-[MEMORY](references/memory.md): Memory errors in a build without sanitizers
- [03]-[THREADS](references/threads.md): Deadlocks, dispatch queues, and attaches
- [04]-[OPTIMIZATION](references/optimization.md): Optimized builds
- [05]-[CRASH_REPORTS](references/crash-reports.md): Crash reports and symbolication

## [01]-[ROUTES]

| [INDEX] | [SYMPTOM]                                                | [ROUTE]                                                                     |
| :-----: | :------------------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Wrong value the program computes                         | `address` and `undefined` builds of `references/sanitizers.md`, then `[03]` |
|  [02]   | Value LLDB prints wrong, or cannot read                  | `[03]`                                                                      |
|  [03]   | `std::expected` holding an error                         | `[04]`                                                                      |
|  [04]   | Throw, `std::terminate`, Objective-C exception           | `[05]`                                                                      |
|  [05]   | `EXC_BREAKPOINT`, `SIGTRAP`, `SIGABRT`                   | `[06]`                                                                      |
|  [06]   | Memory error in a program a sanitizer build reaches      | `references/sanitizers.md`                                                  |
|  [07]   | Memory error, over-release, or leak in a host or a build | `references/memory.md`                                                      |
|  [08]   | Hang, data race, wrong order of work                     | `references/threads.md`                                                     |
|  [09]   | Passes at `-O0`, fails optimized                         | `references/optimization.md`                                                |
|  [10]   | Member or type size differing between frames             | `[08]`                                                                      |
|  [11]   | Breakpoint never binds, frame without source             | `[07]`                                                                      |
|  [12]   | Report of a process that ended                           | `references/crash-reports.md`                                               |

## [02]-[LAUNCH]

CTest holds each case's program, arguments, folder, and environment:
1. `ctest --test-dir <build> -N` lists cases, and a name ending `_NOT_BUILT` is a program to build before its cases exist
2. Command and properties of one case:

    ```bash
    ctest --test-dir <build> --show-only=json-v1 | jq '.tests[] | select(.name == "<case>") | {command, properties}'
    ```

3. `session` `launch` takes `command` as `program` and `args`, `WORKING_DIRECTORY` as `cwd`, and `ENVIRONMENT` rows as `env`
4. `environment` of a test preset joins `env`, as the JSON holds none of it

- Catch2 `CHECK` and `REQUIRE` lines bind a location per expansion, so `next` stops on the line again, and a breakpoint in the function under test replaces `step_in`
- `DYLD_` variables go in `env`, as macOS strips them from a launch through a system binary (`/usr/bin/env`, `/usr/bin/timeout`)
- Batch LLDB runs `-o` commands until a crash and `-k` commands after one, so each run ends in `-k quit` with `</dev/null`

## [03]-[VALUES]

Repl readings of a value:

| [INDEX] | [READING]                                              | [MEANING]                      | [NEXT]                               |
| :-----: | :----------------------------------------------------- | :----------------------------- | :----------------------------------- |
|  [01]   | `std::vector` as `size=error:`, broken `std::flat_map` | LLDB older than libc++         | LLDB of libc++'s release or newer    |
|  [02]   | `Couldn't look up symbols`                             | Member never instantiated      | `frame variable` path                |
|  [03]   | `Ran expression as 'C++14'`, parse error               | DWARF names no later standard  | `settings set target.language c++20` |
|  [04]   | `std::expected` as a type name                         | No summary                     | Summary below                        |
|  [05]   | `invalid operands` in a breakpoint condition           | No `operator==` in the program | `<string>.compare("<text>") == 0`    |
|  [06]   | `<variable not available>`, `<no location, ...>`       | Optimized code                 | `references/optimization.md`         |
|  [07]   | `Can't evaluate ... without a running target`          | Core                           | `frame variable` path                |
|  [08]   | `no variable information is available`                 | `-gline-tables-only`           | Build with `-g`                      |

- `printf '#include <version>\n_LIBCPP_VERSION\n' | <compiler> <flags> -E -x c++ - | tail -1` prints a translation unit's libc++ release (`220106` is 22.1.6)
- `lldb-dap --version` prints the session's LLDB release, as sessions run the `lldb-dap` on `PATH` before Xcode's
- Newer LLDB reads an older libc++, and Xcode's LLDB reads Xcode's libc++ alone
- `frame variable` paths index and dereference with no code run (`orders[0].name`, `*unique`, `*shared`), in a core and for members no code instantiates
- `frame variable -R <container>` prints raw members (`__begin_`, `__cap_`), so a reference outside that range points into a freed buffer
- `.size()`, `[]`, `.c_str()`, and `.find()` in a condition stop at every hit with an error, while `.compare()` runs from the libc++ dylib
- Conditions on members of a trivial type run everywhere
- `target.import-std-module` stays off, as it fails LLVM's expressions and returns wrong values from Xcode's

Summary and children of `std::expected` for one session:

```text
type summary add -e -x "^std::(__[0-9]+::)?expected<" --summary-string "has_value=${var.__repr_.__v.__has_val_}"
type filter add -x "^std::(__[0-9]+::)?expected<" --child __repr_.__v.__union_.__v.__val_ --child __repr_.__v.__union_.__v.__unex_
```

Both children print, and `has_value` names the live one.

## [04]-[EXPECTED]

Refusals show where they are read, so a stop at creation finds their line:
1. Unoptimized code: repl command stops once per refusal created, frame 1 its line

    ```text
    breakpoint set -r "^std::(__[0-9]+::)?unexpected<<Error>>::unexpected" -c "__error.<member> == <value>"
    ```

2. Optimized code: `breakpoint set -A -p "std::unexpect(ed)?[ {(,]"` binds each source line naming `std::unexpected` or `std::unexpect`, inlined copies included
3. Stops of step 2 come where the line's code runs, its `if` test included, so `next` shows whether the refusal is taken

- Refusals inside a monadic chain (`and_then`, `transform`) stop with frame 1 the refusing callback, and `bt` lists the chain's line above libc++'s `and_then` frames
- `__error` is the constructor's parameter, so a condition reads its members (`__error.code == 5`) or compares an enumerator (`__error == Refusal::Missing`)
- Constructor breakpoints miss `{std::unexpect, ...}`, which constructs in place, and bind nothing once inlined

## [05]-[EXCEPTIONS]

Frames of an uncaught exception's `SIGABRT` decide where its throw is found:

| [INDEX] | [FRAMES]                                             | [CAUSE]                              | [THROW_LINE]              |
| :-----: | :--------------------------------------------------- | :----------------------------------- | :------------------------ |
|  [01]   | `__cxa_throw` under `std::terminate`                 | No handler on the thread             | First frame with source   |
|  [02]   | `__clang_call_terminate`, then a `noexcept` function | Exception left a `noexcept` function | Unwound, `cpp_throw` stop |
|  [03]   | `__cxa_rethrow`                                      | `throw;` in a handler                | Unwound, `cpp_throw` stop |

`cpp_throw` filters stop at each throw, handled ones included, until a condition names the type and message:

```json
{
    "filter": "cpp_throw",
    "condition": "(int)strcmp(*(char**)($arg2+8),\"<mangled type>\")==0 && (int)strcmp(((std::exception*)$arg1)->what(),\"<what>\")==0"
}
```

- `c++filt -t <mangled type>` reads one back, and names outside namespaces are their length and spelling (`7Failure`)
- Frame 0 is `__cxa_throw`, `$arg1` the thrown object, `$arg2` its `std::type_info`, and frame 1 the `throw`
- `objc_throw` stops take `po $arg1`, which prints the `NSException` reason

## [06]-[TRAPS]

Stop text decides, in order:

| [INDEX] | [STOP_REASON]                                                         | [CAUSE]                                                         |
| :-----: | :-------------------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `libc++: <header>:<line>: libc++ Hardening assertion ... failed: ...` | Precondition of a library call, caller frame selected           |
|  [02]   | `Undefined Behavior Sanitizer: <check> in '<expression>'`             | `-fsanitize-trap`                                               |
|  [03]   | `Bounds check failed: ...`                                            | `-fbounds-safety` of Apple clang, C alone                       |
|  [04]   | `<category>: <message>`, frame 0 `__clang_trap_msg$...`               | `__builtin_verbose_trap`                                        |
|  [05]   | `EXC_BREAKPOINT` in `libsystem_malloc`, `libdispatch`, `libplatform`  | `process status -v` prints `BUG IN CLIENT OF <LIBRARY>: ...`    |
|  [06]   | `EXC_BREAKPOINT` in `___forwarding___`                                | Message to a zombie, its class and selector on standard error   |
|  [07]   | `SIGABRT`                                                             | Message on standard error: `assert`, libc++ debug mode, `throw` |
|  [08]   | `EXC_BAD_ACCESS` in `___chkstk_darwin`                                | Stack overflow, frame 1 the recursion                           |

libc++ hardening modes compile their checks in, so a mode with no check for a defect stops nothing:

| [INDEX] | [DEFECT]                                                         | [FIRST_MODE]                                                          |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Index, empty `optional`, wrong side of `expected`, `string_view` | `_LIBCPP_HARDENING_MODE_FAST`                                         |
|  [02]   | `std::string` from a null pointer                                | `_LIBCPP_HARDENING_MODE_EXTENSIVE`                                    |
|  [03]   | Comparator without strict weak ordering                          | `_LIBCPP_HARDENING_MODE_DEBUG`                                        |
|  [04]   | Iterator past a `span`, `string`, or `vector`                    | Same modes with `_LIBCPP_ABI_BOUNDED_ITERATORS` and its `_IN_` macros |
|  [05]   | Iterator or reference a container invalidated                    | No mode, `-fsanitize=address`                                         |

- `FAST` and `EXTENSIVE` trap with no message on standard error, `DEBUG` prints one and aborts
- Modes are per translation unit: `-D_LIBCPP_HARDENING_MODE=...` on one unit leaves a library it links unchecked

## [07]-[DEBUG_INFORMATION]

LLDB on macOS reads `<program>.dSYM` beside a program, else objects its debug map names:

| [INDEX] | [READING]                                                       | [NEXT]                                                |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | `debug map object file "<object>" changed ... since ... linked` | Link again                                            |
|  [02]   | `... containing debug info does not exist`                      | Build again, or write a dSYM while objects exist      |
|  [03]   | `symbol file ... does not match any existing module`            | Other link's dSYM, compare `dwarfdump --uuid` of both |
|  [04]   | Function breakpoint binds, line breakpoint does not             | Read `frame variable`, which prints row [01] or [02]  |

- Stale dSYMs beside a program are skipped with no message, and LLDB reads its debug map
- Rows [01] and [02] print at `frame variable` and in a module's symbol status, never in the answer to a breakpoint

## [08]-[ODR_VIOLATIONS]

Definitions of one class or inline function that differ between units link with no diagnostic, and no sanitizer or `-flto -Wodr` reports them. Signs and proof:
1. Frame 0's file is one unit's copy, called from another unit that defines its own
2. `frame variable <member>` differs between that frame and `up` for one address, while `expression sizeof(<Type>)` prints one value in both
3. `dwarfdump --name <Type> <object> <object>` prints a `DW_AT_byte_size` and `DW_AT_decl_file` per definition, which differ
4. `nm -m <object> <object> | rg '<mangled function>'` prints `weak external` in each, and `-Wl,-map,<file>` names whose copy the linker kept

Repairs rename one type, or move it into an unnamed namespace, as compiler and link order decide which copy runs.
