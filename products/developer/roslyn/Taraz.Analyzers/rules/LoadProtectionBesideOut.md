# [TRZ2017]

Load protection result read beside its out value, read one.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                           |
| :-----: | :------- | :-------------------------------- |
|  [01]   | Name     | `LoadProtectionBesideOut`         |
|  [02]   | Category | `Rhino.RhinoCommon`               |
|  [03]   | Severity | Error                             |
|  [04]   | Analyzer | `LoadProtectionBesideOutAnalyzer` |
|  [05]   | Code fix | None                              |
|  [06]   | Reported | Per syntax, symbol, or operation  |

## [02]-[REFUSES]

`IsLoadProtected` and `GetLoadProtection` set their `out` value for every `false` result, so reading both answers one question twice with contradicting values.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` result read beside `{1}`, an out value the host sets `true` for every `false` result, write `_ = <call>` and read `{1}` alone, or pass `out _` and read the result alone
```
