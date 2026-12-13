# [TRZ1020]

Optional failure beside a `bool` member, return a result type.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `OptionalFailureField`           |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `OptionalFailureFieldAnalyzer`   |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Classes, structs, and records storing an instance `bool` beside a stored optional failure (`Option` of an `Error` or `Exception`, a nullable `Error` or `Exception`, `Fin<Unit>`, or `Either` or `Validation` of a failure and `Unit`) admit states no result reaches, where `Fin<T>` or one union case per state holds each state alone. Computed members add no state, and union case records, records implementing an interface, and types mapped through `JsonPropertyName` mirror another shape and stay.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` holds an optional failure beside `bool` `{1}`, return `Fin<T>` or a union with one case per result state
```
