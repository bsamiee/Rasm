# [TRZ3122]

Fold restates a sum, call `Sum`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `FoldedSum`                      |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `FoldedSumAnalyzer`              |
|  [05]   | Code fix | `ExpressionsCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

A seeded `Fold` or `Aggregate` restates `Sum` when the selected sum overload preserves the result type, zero seed, and accumulation.

`Sum` checks integer overflow and accumulates `float` values in `double`. Unchecked integer folds and single-precision folds retain their arithmetic.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` restates a sum, write `{1}.Sum({2} => {3})`
```
