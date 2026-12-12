# [SANITIZERS]

## [01]-[SELECTION]

Compile with `-g -fno-omit-frame-pointer` and instrument the code that performs the suspect operations. Link the executable through the compiler driver with the selected sanitizer flags.

| [INDEX] | [DEFECT]                                              | [FLAG]                                          | [COMPILERS]                    |
| :-----: | :---------------------------------------------------- | :---------------------------------------------- | :----------------------------- |
|  [01]   | Out-of-bounds access, use after free, double free     | `-fsanitize=address`                            | LLVM, Apple                    |
|  [02]   | Signed overflow, shift, alignment, null, `bool`, enum | `-fsanitize=undefined`                          | LLVM, Apple                    |
|  [03]   | Lossy implicit integer or bit-field conversion        | `-fsanitize=implicit-conversion`                | LLVM, Apple                    |
|  [04]   | Division of a float by zero                           | `-fsanitize=float-divide-by-zero`               | LLVM, Apple                    |
|  [05]   | Wrong dynamic type or expired object                  | `-fsanitize=vptr`                               | LLVM, Apple                    |
|  [06]   | Data race, lock order                                 | `-fsanitize=thread`                             | LLVM, Apple                    |
|  [07]   | Strict-aliasing violation                             | `-fsanitize=type`                               | LLVM                           |
|  [08]   | Allocation, lock, or system call in real-time code    | `-fsanitize=realtime`, `[[clang::nonblocking]]` | LLVM                           |
|  [09]   | Leak                                                  | `-fsanitize=leak`, or `address`                 | LLVM                           |
|  [10]   | Use of uninitialized data                             | `-fsanitize=memory`                             | LLVM on Linux, FreeBSD, NetBSD |

- Select checks such as `implicit-conversion`, `float-divide-by-zero`, `vptr`, and `unsigned-integer-overflow` separately from `undefined`
- Use `-fno-sanitize-recover=all` to exit at the first UBSan report
- `-fsanitize=undefined -fsanitize-trap=undefined` traps without a runtime. `vptr` requires RTTI and the UBSan runtime
- Run `address`, `thread`, `type`, and `memory` in separate builds. Run `realtime` separately from those and `undefined`
- Use `-fsanitize-address-use-after-scope` for expired stack locals and `-fsanitize-address-use-after-return=always` for returned frames
- Instrument dependencies for MemorySanitizer. Add `-fsanitize-memory-track-origins` for the allocation and stores that propagated uninitialized data
- Inspect the link command with the compiler driver's `-###` and verify the selected runtime exists for the target

## [02]-[OPTIONS]

`<SANITIZER>_OPTIONS=help=1` prints runtime options and values. Options to enable checks or change report behavior:

| [INDEX] | [OPTION]                                                           | [EFFECT]                                       |
| :-----: | :----------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `ASAN_OPTIONS=detect_stack_use_after_return=1`                     | Pointer to a returned function's local, macOS  |
|  [02]   | `ASAN_OPTIONS=alloc_dealloc_mismatch=1`                            | `new[]` freed by `delete`, macOS               |
|  [03]   | `ASAN_OPTIONS=check_initialization_order=1:strict_init_order=1`    | Global initialization order on Linux           |
|  [04]   | `ASAN_OPTIONS=detect_leaks=1`                                      | Leak detection with ASan on supported runtimes |
|  [05]   | `TSAN_OPTIONS=ignore_noninstrumented_modules=0:detect_deadlocks=1` | Lock-order inversion on macOS                  |
|  [06]   | `TYSAN_OPTIONS=halt_on_error=1`                                    | Abort after the first report                   |
|  [07]   | `RTSAN_OPTIONS=halt_on_error=0`                                    | Continue after real-time constraint reports    |

- Add `second_deadlock_stack=1` to ThreadSanitizer's options to show where each held lock was taken
- Where ThreadSanitizer exposes `enable_adaptive_delay`, set it to `1` to vary scheduling at synchronization points
- Set `UBSAN_OPTIONS=print_stacktrace=1` and put `llvm-symbolizer` on `PATH` for UBSan source stacks. Compile with `-fno-sanitize-merge`

## [03]-[STOPS]

With LLDB's ASan, UBSan, or TSan runtime plugin active, `thread info -s` reads the stop's report as JSON. ASan's `address` field is decimal.

- For a heap address from the current run, `memory history <address>` reads the ASan allocation and free stacks when recorded
- For a stack address, inspect the frame and variable named in the report
- In a race report, read both access stacks and the synchronization between them. A lock-order report names a potential cycle
- Select the program frame before reading its locals, or pass its index as `frame` to the debugger's `evaluate` call
- Set `ASAN_SYMBOLIZER_PATH` to the path of `llvm-symbolizer`. Use `dsymutil` on macOS to include file and line information

## [04]-[STATIC_CHECKS]

| [INDEX] | [DEFECT]                                          | [CHECK]              | [COMPILERS] |
| :-----: | :------------------------------------------------ | :------------------- | :---------- |
|  [01]   | View, reference, or iterator outliving its object | `-Wlifetime-safety`  | LLVM        |
|  [02]   | Nonblocking function calling one that can block   | `-Wfunction-effects` | LLVM, Apple |
|  [03]   | Uninitialized read, null dereference on a path    | `clang++ --analyze`  | LLVM, Apple |

- Check invalidated borrows with `-Wlifetime-safety-experimental-invalidation` (`-Wlifetime-safety-invalidation` on some Clang builds)
- Use `-Wlifetime-safety-suggestions` to locate missing borrow annotations
- `-Wfunction-effects` checks the caller's constraint against declared or inferred callee effects
