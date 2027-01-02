# [OPTIMIZATION]

## [01]-[CLASSIFICATION]

Keep the failing optimization level, defines, link flags, and input. Change one diagnostic flag at a time, then check the suspect cause with the original flags.

| [INDEX] | [TEST]                                                         | [SUSPECT]                        | [CHECK]                |
| :-----: | :------------------------------------------------------------- | :------------------------------- | :--------------------- |
|  [01]   | `-fno-strict-aliasing` changes the result                      | Access through an unrelated type | `-fsanitize=type`      |
|  [02]   | `-fwrapv` changes the result                                   | Signed overflow                  | `-fsanitize=undefined` |
|  [03]   | `-ftrivial-auto-var-init=zero` and `=pattern` differ in output | Uninitialized local              | `clang++ --analyze`    |

- For floating results that `-ffp-contract=off` changes, compare rounding and fused multiply-add behavior against the numerical contract

Bisect optimization passes after narrowing the failure to one translation unit or a link-time optimization step:
1. Compile with `-mllvm -opt-bisect-limit=-1` to list numbered passes. For LTO with lld or ld64, pass `-Wl,-mllvm,-opt-bisect-limit=-1` at link time
2. Try a limit of `0` to confirm opposite behavior, then bisect for adjacent passing and failing limits
3. Compare IR or assembly at those limits and check whether the transformation depends on a source invariant the program violates

## [02]-[VALUES]

Optimized frames read `[opt]`, inlined ones `[inlined]`. A local without a location can be outside its live range or removed by optimization. Flags that improve debug information:

| [INDEX] | [FLAGS]                         | [EFFECT]                              |
| :-----: | :------------------------------ | :------------------------------------ |
|  [01]   | `-Og -g`                        | Debug-oriented optimization           |
|  [02]   | `-g -fextend-variable-liveness` | Extends live ranges of user variables |

- Inspect location ranges with `image lookup -v --show-variable-ranges -a $pc` and move the stop to an address that holds the local
- When a function breakpoint binds inline instances, select the call site whose input reproduces the failure
- Inspect the call instructions before reading argument registers of an internal function with an optimized calling convention
