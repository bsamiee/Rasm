# [TRZ1020]

Stored flag repeats the failure outcome.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `OptionalFailureField`           |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `OptionalFailureFieldRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Store one result when a Boolean member copies another member's result case or decides whether it holds an error, and both members are fixed at initialization.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` and `{1}` store one outcome twice, store a `Fin<T>` or a union with one case per result state
```
