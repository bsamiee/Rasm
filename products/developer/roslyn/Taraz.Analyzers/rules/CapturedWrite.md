# [TRZ3104]

Callback value passed out through a captured write, return it in the result.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `CapturedWrite`                  |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CapturedWriteRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside the callback that wrote them.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` passes a value out of a callback through a write outside its result
```
