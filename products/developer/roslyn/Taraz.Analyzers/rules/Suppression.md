# [TRZ3120]

Diagnostic suppressed in source, fix the cause.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `Suppression`                    |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SuppressionRule`                |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`#pragma warning disable` and `[SuppressMessage]` in source hide a finding at its site, where the cause gets fixed or a rule flagging correct code gets rebuilt where it is configured.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` suppresses {1} in place of fixing it, fix the cause the diagnostic names, or rebuild or delete the rule when it flags correct code
```
