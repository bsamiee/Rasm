# [OPTIMIZATION]

Covers programs that pass at `-Onone` and fail at `-O`, and compiler runs that crash. Optimizer passes rely on promises a program made, so most failures at `-O` are a broken promise and few are compiler defects.

## [01]-[SEPARATION]

Release builds change more than optimization, so find which change matters first:

| [INDEX] | [BUILD]                                                         | [ISOLATES]                                                  |
| :-----: | :-------------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `swift build -Xswiftc -O`                                       | Optimizer, `#if DEBUG` code kept and `assert` dropped       |
|  [02]   | `swift build -c release -Xswiftc -assert-config -Xswiftc Debug` | `assert` conditions, and text of each failed `precondition` |
|  [03]   | `.unsafeFlags(["-Onone"])` in `swiftSettings` of one target     | Module that holds the defect                                |
|  [04]   | `@_optimize(none)` on one function                              | Function that holds it, a probe to remove once it answers   |

- Give each build its own `--scratch-path`, as every flag above rebuilds all modules it reaches
- Crash with no message takes `-assert-config Debug` first, as it keeps optimization and prints the text of its check

## [02]-[CAUSES]

Promises that only optimized code relies on:

| [INDEX] | [SYMPTOM]                               | [BROKEN_PROMISE]                               | [PROOF]                           |
| :-----: | :-------------------------------------- | :--------------------------------------------- | :-------------------------------- |
|  [01]   | Loop over a flag never ends             | No other thread writes a plain value           | Thread sanitizer in a debug build |
|  [02]   | Garbage past the end, no trap           | `UnsafeBufferPointer` index is in bounds       | Address sanitizer, or debug build |
|  [03]   | Work inside `assert(...)` never happens | Condition has no effect a caller needs         | `-assert-config Debug` build      |
|  [04]   | Value changes from run to run           | Memory of `allocate(capacity:)` is initialized | Initialize, then compare runs     |
|  [05]   | Wrong result under load                 | Accesses are ordered                           | Thread sanitizer                  |

- Thread sanitizer reports a polled flag in a debug build, while its instrumentation of `-O` code ends that loop and reports nothing
- Polled flags take `Atomic<Bool>` with an `.acquiring` load and a `.releasing` store, or a `Mutex` around each access
- `-Ounchecked` drops `precondition` as well and assumes its condition holds, so a false one runs on

## [03]-[BISECTION]

Compiler runs number their passes, so doubling a count until it fails and then halving the range names the pass that exposes a defect. Package builds hide pass output, so compile the module's files directly, with `-wmo` for one numbering over all of them:

```bash
passes() { swiftc -O -wmo <files> -o <binary> -Xllvm -sil-opt-pass-count=$1 && <test>; }
low=0 high=1000
while passes $high; do low=$high high=$(( high * 2 )); done
while (( high - low > 1 )); do
    count=$(( (low + high) / 2 ))
    if passes $count; then low=$count; else high=$count; fi
done
swiftc -O -wmo <files> -o <binary> -Xllvm -sil-opt-pass-count=$high -Xllvm -sil-print-last
```

- `-sil-print-last` prints the pass name and its function before and after it, and the difference shows what moved (`LoopInvariantCodeMotion`)
- Test must end a hang itself, as a hoisted loop otherwise stops the search
- Doubling never ends for a build that passes, and a build that fails at every count fails in an LLVM pass
- `-Xfrontend -disable-sil-perf-optzns` passing means a SIL pass, and `-Xfrontend -disable-llvm-optzns` passing means an LLVM pass
- LLVM passes take `-Xllvm -opt-bisect-limit=<n>`, with `-1` printing every number

Changed instruction decides the report: `load` or `begin_access` that left a loop points at unordered access in the program, and a change no promise in the source allows is a compiler defect, reported with that function's SIL.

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
- `-Xllvm -sil-opt-pass-count=<n>` stops before pass `#<n>`, so a build that then succeeds proves that pass and leaves earlier ones in place
- Rewrites change the quoted form alone: a closure literal becomes a named function, and a parameter pack one tuple
