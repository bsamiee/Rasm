# [OPTIMIZATION]

For programs that pass at `-Onone` and fail at `-O`, isolate the build change and inspect the assumptions behind the optimized code. For compiler crashes, start with the stack dump.

## [01]-[SEPARATION]

Release builds change more than optimization, so find which change matters first:

| [INDEX] | [BUILD]                                                         | [ISOLATES]                                                  |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `swift build -Xswiftc -O`                                       | Optimizer, `#if DEBUG` code kept and `assert` dropped       |
|  [02]   | `swift build -c release -Xswiftc -assert-config -Xswiftc Debug` | `assert` conditions, and text of each failed `precondition` |
|  [03]   | `.unsafeFlags(["-Onone"])` in `swiftSettings` of one target     | Effect of optimizing that module                            |
|  [04]   | `@_optimize(none)` on one function                              | Effect of optimizing that function                          |

- Give each build its own `--scratch-path`, as every flag above rebuilds all modules it reaches
- Crash with no message takes `-assert-config Debug` first, as it keeps optimization and prints the text of its check

## [02]-[CAUSES]

Check the program’s assumptions against the symptom.

| [INDEX] | [SYMPTOM]                               | [ASSUMPTION]                                   | [EVIDENCE]                        |
| :-----: | :-------------------------------------- | :--------------------------------------------- | :-------------------------------- |
|  [01]   | Loop over a flag never ends             | No other thread writes a plain value           | Thread sanitizer in a debug build |
|  [02]   | Garbage past the end, no trap           | `UnsafeBufferPointer` index is in bounds       | Address sanitizer, or debug build |
|  [03]   | Work inside `assert(...)` never happens | Condition has no effect a caller needs         | `-assert-config Debug` build      |
|  [04]   | Value changes from run to run           | Memory of `allocate(capacity:)` is initialized | Initialize, then compare runs     |
|  [05]   | Wrong result under load                 | Accesses are ordered                           | Thread sanitizer                  |

- Try a debug build for a polled flag. Optimized instrumentation can miss the race
- Polled flags take `Atomic<Bool>` with an `.acquiring` load and a `.releasing` store, or a `Mutex` around each access
- `-Ounchecked` lets the optimizer assume every `precondition` holds. Violating one has undefined behavior

## [03]-[BISECTION]

Separate compiler failures from failures of the compiled program. Keep the reproducing invocation and inputs fixed. For a runtime failure, consider only successful builds and count a failure only when the original symptom recurs. Give a hang a deadline.

Isolate SIL and LLVM optimizations independently. Disabling a stage can change the input to later passes, so a passing build alone cannot identify the faulty pass.

| [INDEX] | [STAGE] | [DISABLE]                              | [LIMIT]                          |
| :-----: | :------ | :------------------------------------- | :------------------------------- |
|  [01]   | SIL     | `-Xfrontend -disable-sil-perf-optzns`   | `-Xllvm -sil-opt-pass-count=<n>`  |
|  [02]   | LLVM    | `-Xfrontend -disable-llvm-optzns`       | `-Xllvm -opt-bisect-limit=<n>`    |

Bisect between a known passing count and a known failing count for the same stage and compiler invocation. Compare adjacent counts at the boundary. A later pass can mask an earlier failure.

- Use `-wmo` for module-wide numbering only when the failure reproduces under whole-module optimization
- For SIL, add `-Xllvm -sil-print-last` to see the last optimized function before and after the pass
- For LLVM, `-Xllvm -opt-bisect-limit=-1` lists the numbered optimizations
- When a `load` moves out of a loop, establish whether writes are ordered. Include the changed SIL in a report of an invalid transformation

## [04]-[OPTIMIZED_VALUES]

LLDB reads an optimized frame with gaps:
- Locals print `value may have been optimized out` once their register has another use, so stop on the line assigning them
- Arguments lost that way read in the caller's frame
- Inlined calls print as frames marked `[inlined]`, and a breakpoint by name holds one location per inlined copy beside its function
- `@inline(never)` on the suspect function gives it one frame with its arguments and leaves its body optimized

## [05]-[COMPILER_CRASHES]

`swift-frontend` crashes in code that passes `swiftc -typecheck`, so an editor shows no error. Its output holds a numbered `Stack dump:`, and the last numbered line above the native frames names the source form to rewrite:

| [INDEX] | [LAST_LINE]                                                 | [PHASE]                  | [NAMES]                                  |
| :-----: | :---------------------------------------------------------- | :----------------------- | :--------------------------------------- |
|  [01]   | `While silgen <kind> ... at [<file>:<line>:<column> ...]`   | Lowering, in every build | Expression, quoted under `RangeText`     |
|  [02]   | `While running pass #<n> SILFunctionTransform "<pass>" ...` | Optimizer                | Function, read by `xcrun swift-demangle` |
|  [03]   | `While emitting IR SIL function "<name>"`                   | Code generation          | Same, its line under `for`               |

- `Failed frontend command:` in `swift build` output repeats the crash alone, and one file with its flags under `xcrun swiftc` reduces it
- For an optimizer crash, compare the last successful pass with the pass named in the stack dump
- Rewrites change the quoted form alone: a closure literal becomes a named function, and a parameter pack one tuple
- Without an `error:` line, builds print the crash alone, so search a failing log for `Stack dump:` before trusting a count of errors

Forms the 6.5 development compiler crashes on, each with the form that compiles:

| [INDEX] | [FORM]                                                                           | [REWRITE]                                   |
| :-----: | :------------------------------------------------------------------------------- | :------------------------------------------ |
|  [01]   | `async` closure with a capture list that splits or returns a tuple               | No capture list, or one parameter           |
|  [02]   | Case key path on a `Result` whose success is `Void` or a tuple                   | Property that switches over the `Result`    |
|  [03]   | Dynamic member read without a base in an extension of its type                   | `switch` over the value, or `self.<member>` |
|  [04]   | `async` closure with a typed throw passed where any error may be thrown          | Untyped `throws`                            |
