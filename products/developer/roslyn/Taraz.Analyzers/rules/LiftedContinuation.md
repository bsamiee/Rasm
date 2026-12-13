# [TRZ1011]

`IO.lift` thunk, `IO.pure` value, or `Pure` value lifting what is already evaluated, write the value.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `LiftedContinuation`             |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `LiftedContinuationAnalyzer`     |
|  [05]   | Code fix | `LanguageExtCodeFix`             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

An `IO` continuation that only projects a value uses `Map` or a query `let`. Returning the input unchanged leaves the `Bind` receiver. A continuation lifting an unchanged `Fin` or `Either` binding can lift the value directly.

Keep a thunk that reads a mutable binding, calls a fallible operation, or holds a standalone failure until the effect runs.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` lifts what `{0}` already evaluates, write `{2}`
```
