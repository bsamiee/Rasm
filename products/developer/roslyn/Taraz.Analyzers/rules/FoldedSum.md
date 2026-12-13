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

`Fold` and `Aggregate` from a zero seed of `int`, `long`, `float`, `double`, or `decimal` adding a term that reads no accumulator restate `Sum` over a selector, which also checks `int` and `long` overflow.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` restates a sum, write `{1}.Sum({2} => {3})`
```
