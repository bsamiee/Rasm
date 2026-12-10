# [OPTIMIZATION]

Covers defects that show in an optimized build alone, and reading values where the optimizer moved or dropped them.

## [01]-[CLASSIFICATION]

Rebuild at `-O2` with one diagnostic flag change at a time. Changed results narrow the search but do not prove a cause:

| [INDEX] | [TEST]                                                         | [SUSPECT]                        | [CHECK]                |
| :-----: | :------------------------------------------------------------- | :------------------------------- | :--------------------- |
|  [01]   | `-fno-strict-aliasing` restores `-O0` output                   | Access through an unrelated type | `-fsanitize=type`      |
|  [02]   | `-fwrapv` restores `-O0` output                                | Signed overflow                  | `-fsanitize=undefined` |
|  [03]   | `-ftrivial-auto-var-init=zero` and `=pattern` differ in output | Uninitialized local              | `clang++ --analyze`    |
|  [04]   | No test changes output                                         | Unresolved                       | Pass bisection below   |

- For floating results that `-ffp-contract=off` changes, compare rounding and fused multiply-add behavior against the numerical contract

Pass bisection restricts optional compiler transformations to find where behavior changes:
1. `-mllvm -opt-bisect-limit=-1` on the unit's compile prints `BISECT: running pass (<n>) <pass> on <target>` for bisectable passes
2. Rebuild with `-mllvm -opt-bisect-limit=<n>`, halving the range of `<n>` by whether the failure shows
3. Compare the adjacent passing and failing limits to name the pass and affected function or module, `c++filt` demangles a function name
4. Check source and generated code to distinguish source defects from compiler defects

## [02]-[VALUES]

Optimized frames read `[opt]`, inlined ones `[inlined]`. A local without a location can be outside its live range or removed by optimization. Flags that improve debug information:

| [INDEX] | [FLAGS]                             | [EFFECT]                              |
| :-----: | :---------------------------------- | :------------------------------------ |
|  [01]   | `-Og -g`                            | Debug-oriented optimization           |
|  [02]   | `-O2 -g -fextend-variable-liveness` | Extends live ranges of user variables |

- Stop at lines where the required local is live
- Function breakpoints bind each inlined copy, and `up` reads the caller's values
- Registers of unused parameters of a `static` function hold no argument, as the optimizer drops them from its calls
