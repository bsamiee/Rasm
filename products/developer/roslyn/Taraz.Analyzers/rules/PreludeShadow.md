# [TRZ1021]

Declaration hides a `Prelude` member, rename it.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `PreludeShadow`                  |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `PreludeShadowAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Locals, parameters, range variables, and properties named after a static member of `LanguageExt.Prelude` hide it in every expression of their scope.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` hides `Prelude.{0}`, rename the declaration after what its value holds
```
