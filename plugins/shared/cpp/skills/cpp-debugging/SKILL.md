---
name: cpp-debugging
description: "Use when C, C++, or Objective-C fails at runtime or needs crash symbolication, including wrong values, std::expected errors, exceptions, traps, lifetime errors, hangs, data races, leaks, and failures confined to optimized builds"
---

# [CPP_DEBUGGING]

Use `tool:tool-debugging` for debugger sessions.

[REFERENCES]:
- [01]-[SANITIZERS](references/sanitizers.md): Sanitizer builds, options, report stops, and lifetime warnings
- [02]-[MEMORY](references/memory.md): Memory errors in a build without sanitizers
- [03]-[THREADS](references/threads.md): Deadlocks, dispatch queues, and attaches
- [04]-[OPTIMIZATION](references/optimization.md): Defects and values of optimized builds
- [05]-[CRASH_REPORTS](references/crash-reports.md): Crash reports and symbolication

## [01]-[LAUNCH]

Read the selected CTest case using the failing test preset, or replace `--preset "<preset>"` with `--test-dir "<build>"` and select `-C` for a multi-config build.

```bash
ctest --preset "<preset>" --show-only=json-v1 |
    jq --arg name "<case>" '.tests[] | select(.name == $name) | {command, properties}'
```

- Build the test if its command is missing. Use its first command element as `program`, the rest as `args`, and `WORKING_DIRECTORY` as `cwd`
- If `WORKING_DIRECTORY` is absent, use the binary directory containing the test's registration
- Overlay test `ENVIRONMENT` on the resolved preset environment, then apply `ENVIRONMENT_MODIFICATION` in order
- Pass changed values in `env`. Omit explicitly unset variables from `env` and set `target.unset-env-vars` to their names before launch
- Set `DYLD_` variables on the debugger's target launch. A restricted launcher such as `/usr/bin/env` can strip them from its inherited environment
- When CTest launches a wrapper, preserve its setup and debug the process that runs the failing code
- Break in the function under test if stepping on a Catch2 `CHECK` or `REQUIRE` enters the assertion machinery
- In batch LLDB, use `-o 'run' -o 'bt'` at a breakpoint or `-o 'run' -k 'bt' -k 'quit' </dev/null` at a crash or sanitizer stop

## [02]-[DEBUG_INFORMATION]

On macOS, LLDB reads a matching dSYM or falls back to the object files in the executable's debug map.

| [INDEX] | [READING]                                                       | [NEXT]                                           |
| :-----: | :-------------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `debug map object file "<object>" changed ... since ... linked` | Link again                                       |
|  [02]   | `... containing debug info does not exist`                      | Build again, or write a dSYM while objects exist |
|  [03]   | `symbol file ... does not match any existing module`            | Load symbols whose UUID matches the loaded image |
|  [04]   | Function breakpoint binds, line breakpoint stays pending        | Check line tables and `target.source-map`        |
|  [05]   | Lines resolve, variables absent with `-gline-tables-only`       | Rebuild the affected unit with `-g`              |

## [03]-[STOP_REASONS]

Read the stop reason and backtrace together.

| [INDEX] | [STOP_REASON]                                                         | [NEXT]                                                       |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | `libc++: <header>:<line>: libc++ Hardening assertion ... failed: ...` | Inspect the library call's precondition and caller           |
|  [02]   | `Undefined Behavior Sanitizer: <check> in '<expression>'`             | Inspect the operation instrumented by `-fsanitize-trap`      |
|  [03]   | `Bounds check failed: ...`                                            | Check pointer bounds in C code built with `-fbounds-safety`  |
|  [04]   | `<category>: <message>`, inline frame `__clang_trap_msg$...`          | Inspect the `__builtin_verbose_trap` site                    |
|  [05]   | `EXC_BREAKPOINT` in `libsystem_malloc`, `libdispatch`, `libplatform`  | `process status -v` prints `BUG IN CLIENT OF <LIBRARY>: ...` |
|  [06]   | `EXC_BREAKPOINT` in `___forwarding___`                                | Check standard error for a zombie's class and selector       |
|  [07]   | `signal SIGABRT`, `std::__terminate` among frames                     | Termination, inspect surrounding frames                      |
|  [08]   | `signal SIGABRT`, `abort` among frames                                | Inspect its caller and standard error                        |
|  [09]   | `EXC_BAD_ACCESS` in `___chkstk_darwin`                                | Check stack use and repeated frames                          |

`-ftrap-function=abort` can lower a trap to an abort call, leaving the original trap reason absent from the stop.

## [04]-[EXCEPTIONS]

Look for these frames when termination follows a throw.

| [INDEX] | [FRAMES]                               | [CAUSE]                         | [THROW_LINE]               |
| :-----: | :------------------------------------- | :------------------------------ | :------------------------- |
|  [01]   | `__cxa_throw` under `std::__terminate` | No handler found                | Thrower's source frame     |
|  [02]   | `__clang_call_terminate`               | Terminating cleanup or boundary | Rerun with `cpp_throw`     |
|  [03]   | `__cxa_rethrow`                        | Bare `throw;`                   | Handler and original throw |

Arm `cpp_throw` in lldb-dap or `breakpoint set -E c++` in LLDB. Select the first throwing source frame in `bt` and read arguments and locals with `frame variable`.

- Filter unrelated throws with a conditional breakpoint at the source throw site
- At an `objc_throw` stop, inspect the exception with `expression -l objc -O -- (id)$arg1` in the runtime's throw frame

## [05]-[HARDENING]

`-D_LIBCPP_HARDENING_MODE=<mode>` selects the checks inserted when compiling against libc++ headers.

| [INDEX] | [DEFECT]                                                                       | [FIRST_MODE]                       |
| :-----: | :----------------------------------------------------------------------------- | :--------------------------------- |
|  [01]   | Invalid indexing, unchecked access to an inactive `optional` or `expected` arm | `_LIBCPP_HARDENING_MODE_FAST`      |
|  [02]   | `std::string` from a null `const char*`                                        | `_LIBCPP_HARDENING_MODE_EXTENSIVE` |
|  [03]   | Invalid sort comparator detected by a debug check                              | `_LIBCPP_HARDENING_MODE_DEBUG`     |

Iterator checks require the libc++ ABI option for that container, such as `_LIBCPP_ABI_BOUNDED_ITERATORS_IN_VECTOR`. Keep that ABI consistent across binaries.

Where libc++ supports experimental assertion semantics, `-fexperimental-library -D_LIBCPP_ASSERTION_SEMANTIC=<semantic>` changes the failure action:

| [INDEX] | [SEMANTIC]                                 | [EFFECT]                                     |
| :-----: | :----------------------------------------- | :------------------------------------------- |
|  [01]   | `_LIBCPP_ASSERTION_SEMANTIC_QUICK_ENFORCE` | Trap naming the check, `DEBUG` mode included |
|  [02]   | `_LIBCPP_ASSERTION_SEMANTIC_ENFORCE`       | Reports failure and terminates               |

Continuing after a hardening failure has undefined behavior. Stop at the offending precondition and fix its caller.

## [06]-[VALUES]

Read arguments, locals, and field paths with `frame variable` before evaluating an expression in the target.

| [INDEX] | [READING]                                               | [MEANING]                     | [NEXT]                                |
| :-----: | :------------------------------------------------------ | :---------------------------- | :------------------------------------ |
|  [01]   | `std::vector` as `size=error:`, broken `std::flat_map`  | Formatter, layout, or storage | `frame variable -R <container>`       |
|  [02]   | `Couldn't look up symbols`                              | Unresolved expression symbols | `frame variable` path                 |
|  [03]   | Expression parser rejects valid C++ syntax              | Inferred expression language  | `expression -l <language> -- <expr>`  |
|  [04]   | `std::expected` as a type name                          | No summary                    | Read raw discriminator and active arm |
|  [05]   | `<variable not available>`, `<no location, ...>`        | No location at the current PC | Stop within the local's live range    |
|  [06]   | `Can't evaluate ... without a running target`           | Core                          | `frame variable` path                 |
|  [07]   | Member differs between a frame and `up` for one address | Possible ODR violation        | Compare definitions                   |

- `frame variable` can follow field and subscript paths such as `orders[0].name` without calling a C++ member
- For a borrowed element, compare its address with live element storage
- Write breakpoint conditions against in-scope locals or members if calls to inline functions fail to resolve
- Arm `watchpoint set variable -w write <name>` once the object has storage, then inspect the writing thread and instruction at the stop
- For a known address use `watchpoint set expression -w write -s <byte-count> -- <address>` and rearm if storage moves

## [07]-[EXPECTED]

1. At the consumer, inspect the typed error and identify which producer returned it
2. Break on source paths returning `std::unexpected` or constructing with `std::unexpect`. Follow returning calls that propagate an existing error
3. Follow errors back through `transform_error` and `or_else`. Inspect any `and_then` callback that can introduce the error
4. Filter noisy source stops by the error enumerator or its fields. Check the branch and constructed value when optimized paths share a source line

`breakpoint set -r 'unexpected.*unexpected'` can catch emitted or symbolized inline constructors. Select the application caller to read the inputs that caused the failure.

## [08]-[ODR_VIOLATIONS]

Suspect an ODR violation when translation units disagree on a live object's layout or an inline call resolves to a different definition.

1. Confirm both frames refer to the same address, then compare the loaded images and debug types
2. Run `dwarfdump --show-children --name '<Type>' <first-object> <second-object>` and compare `DW_AT_byte_size` and `DW_AT_data_member_location`
3. Compare preprocessed definitions using each unit's original compile flags. Check macro expansions, name resolution, and ABI settings
4. On macOS, inspect weak definitions with `nm -m` and link with `-Wl,-map,<file>` to identify the object supplying the selected symbol

Repair a shared type or function at its owning definition, including configuration and compile flags that alter it. Give distinct translation-unit-local types internal linkage.
