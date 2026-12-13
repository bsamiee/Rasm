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

`IO` `Bind` and `SelectMany` continuations return no `IO.lift` thunk, `IO.pure` value, or `Pure` value as their whole result, a body with no call or side effect becomes `Map` under `Bind` and `let` in a later `from` clause, a body returning its parameter leaves the `Bind` receiver, a `Fin` or `Either` thunk lifts its value. A thunk returning a local, parameter, or range variable that holds a `Fin` or `Either` lifts it as a value (`IO.lift(fin)`) wherever it sits.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` lifts what `{0}` already evaluates, write `{2}`
```
