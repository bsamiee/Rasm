# [SANITIZERS]

Covers compiler sanitizers on arm64 macOS and Linux, and Clang's lifetime and effect warnings.

## [01]-[SELECTION]

Builds take `-g -fno-omit-frame-pointer` beside their flags. Use `-O0` when a report's locals lack locations, and retain the failing optimization level when the defect depends on it:

| [INDEX] | [DEFECT]                                                | [FLAG]                                          | [COMPILERS]   |
| :-----: | :------------------------------------------------------ | :---------------------------------------------- | :------------ |
|  [01]   | Use after free, scope, or return, overflow, double free | `-fsanitize=address`                            | LLVM, Apple   |
|  [02]   | Signed overflow, shift, alignment, null, `bool`, enum   | `-fsanitize=undefined`                          | LLVM, Apple   |
|  [03]   | Narrowing that changes a value                          | `-fsanitize=implicit-conversion`                | LLVM, Apple   |
|  [04]   | Division of a float by zero                             | `-fsanitize=float-divide-by-zero`               | LLVM, Apple   |
|  [05]   | Downcast or call on an object of another class          | `-fsanitize=vptr`                               | LLVM, Apple   |
|  [06]   | Data race, lock order                                   | `-fsanitize=thread`                             | LLVM, Apple   |
|  [07]   | Access through a type the object lacks                  | `-fsanitize=type`                               | LLVM          |
|  [08]   | Allocation, lock, or system call in real-time code      | `-fsanitize=realtime`, `[[clang::nonblocking]]` | LLVM          |
|  [09]   | Leak                                                    | `-fsanitize=leak`, or `address`                 | LLVM          |
|  [10]   | Uninitialized read                                      | `-fsanitize=memory`                             | LLVM on Linux |

- Rows [03] to [05] and `unsigned-integer-overflow` sit outside `undefined`
- Most UBSan checks report and continue by default, `-fno-sanitize-recover=all` terminates at a report
- `-fsanitize=undefined -fsanitize-trap=undefined` needs no UBSan runtime, inspect the trap's stop reason and source
- `undefined` joins one of `address`, `thread`, or `type`, which refuse each other, and `realtime` refuses all four
- Apple clang accepts `type` and `fuzzer` at compile and fails at link

## [02]-[OPTIONS]

`<SANITIZER>_OPTIONS=help=1` prints runtime options and values. Options to enable checks or change report behavior:

| [INDEX] | [OPTION]                                                           | [EFFECT]                                       |
| :-----: | :----------------------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `ASAN_OPTIONS=detect_stack_use_after_return=1`                     | Pointer to a returned function's local, macOS  |
|  [02]   | `ASAN_OPTIONS=alloc_dealloc_mismatch=1`                            | `new[]` freed by `delete`, macOS               |
|  [03]   | `ASAN_OPTIONS=check_initialization_order=1:strict_init_order=1`    | Global initialization order on Linux           |
|  [04]   | `ASAN_OPTIONS=detect_leaks=1`                                      | Leak under LLVM's runtime, refused by Apple's  |
|  [05]   | `TSAN_OPTIONS=ignore_noninstrumented_modules=0:detect_deadlocks=1` | Lock-order inversion on macOS                  |
|  [06]   | `TYSAN_OPTIONS=halt_on_error=1`                                    | Stop at a report, which otherwise prints alone |
|  [07]   | `RTSAN_OPTIONS=halt_on_error=0`                                    | Continue after real-time constraint reports    |

- ASan's initialization-order check is unsupported on macOS
- `second_deadlock_stack=1` joins row [05] to print where each held lock was taken
- `TSAN_OPTIONS=enable_adaptive_delay=1` of LLVM's runtime delays threads at synchronization to reach rarer interleavings

## [03]-[STOPS]

LLDB stops at an `address`, `undefined`, or `thread` report with frame 0 in the runtime:
1. Stop reason names the kind (`Use of deallocated memory`, `Signed integer overflow`, `Data race detected`)
2. Repl `thread info -s` prints the report as JSON, which names an `address` stop's pointer in decimal under `address`
3. Repl `memory history <address>` prints a heap address's freeing and allocating stacks, and an address of another run an unrelated stack
4. Frames of those stacks name the owner, and the fix goes where it let the pointer outlive the object

- For a stack address without history, inspect the report's variable and frame
- With `realtime` or `type` reports, read the reported call stack, whether the runtime aborts or continues depends on runtime options
- `address` reports an Objective-C over-release as a `SEGV` on an unknown address, so `NSZombieEnabled=YES` replaces it
- Session `evaluate` calls name the program frame's index in `frame`, as they read frame 0 otherwise
- `(<program>:arm64+0x...)` frames -> provide matching debug information and set `ASAN_SYMBOLIZER_PATH` to an installed `llvm-symbolizer`

## [04]-[STATIC_CHECKS]

Compile-time checks:

| [INDEX] | [DEFECT]                                          | [CHECK]              | [COMPILERS] |
| :-----: | :------------------------------------------------ | :------------------- | :---------- |
|  [01]   | View, reference, or iterator outliving its object | `-Wlifetime-safety`  | LLVM        |
|  [02]   | Nonblocking function calling one that can block   | `-Wfunction-effects` | LLVM, Apple |
|  [03]   | Uninitialized read, null dereference on a path    | `clang++ --analyze`  | LLVM, Apple |

- Lifetime analysis is not exhaustive, use `-Wlifetime-safety-invalidation` where supported and run ASan for invalidated storage
- `-Wfunction-effects` checks calls against the caller's constraint, inferring effects from visible function definitions

Annotate a function's borrowing parameters with `[[clang::lifetimebound]]` to expose the lifetime contract to callers:

```cpp
constexpr auto longer(std::string_view first [[clang::lifetimebound]], std::string_view second [[clang::lifetimebound]]) -> std::string_view {
    return first.size() >= second.size() ? first : second;
}
```
