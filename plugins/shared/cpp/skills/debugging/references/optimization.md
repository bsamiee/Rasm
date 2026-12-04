# [OPTIMIZATION]

Covers defects that show in an optimized build alone, and reading values where the optimizer moved or dropped them.

## [01]-[CLASSIFICATION]

Rebuild at `-O2` with one test at a time, and the first test that changes the result names the defect class:

| [INDEX] | [TEST]                                                         | [DEFECT]                         | [CHECK]                |
| :-----: | :------------------------------------------------------------- | :------------------------------- | :--------------------- |
|  [01]   | `-fno-strict-aliasing` restores `-O0` output                   | Access through an unrelated type | `-fsanitize=type`      |
|  [02]   | `-fwrapv` restores `-O0` output                                | Signed overflow                  | `-fsanitize=undefined` |
|  [03]   | `-ftrivial-auto-var-init=zero` and `=pattern` differ in output | Uninitialized local              | `clang++ --analyze`    |
|  [04]   | No test changes output                                         | Other undefined behavior         | Pass bisection below   |

- Floating results that `-ffp-contract=off` changes come from fused multiply-add contraction, which Clang applies on arm64 at `-O0` as at `-O2`
- Uninitialized heap reads at `-O2` can fold to a constant, so `MallocScribble=1` decides them at `-O0` alone

Pass bisection finds the transform and function where undefined behavior turns into a failure:
1. `-mllvm -opt-bisect-limit=-1` on the unit's compile prints `BISECT: running pass (<n>) <pass> on <function>` for every pass
2. Rebuild with `-mllvm -opt-bisect-limit=<n>`, halving the range of `<n>` by whether the failure shows
3. Smallest `<n>` that fails names the pass and the mangled function, and `c++filt` reads its name
4. Undefined behavior sits in that function or one inlined into it, and rows [01] to [03] check it

## [02]-[VALUES]

Optimized frames read `[opt]`, inlined ones `[inlined]`, and `<variable not available>` or `<no location, value may have been optimized out>` mark a local after its last use. Builds keeping values readable to the end of their scope:

| [INDEX] | [FLAGS]                          | [LLVM_CLANG]       | [APPLE_CLANG]      |
| :-----: | :------------------------------- | :----------------- | :----------------- |
|  [01]   | `-Og`                            | Locals, parameters | Locals, parameters |
|  [02]   | `-O2 -fextend-variable-liveness` | Locals, parameters | Parameters         |

- Stops at function entry read no better, as locals of an inlined callee have no location there
- Function breakpoints bind each inlined copy, and `up` reads the caller's values
- Registers of unused parameters of a `static` function hold no argument, as the optimizer drops them from its calls
