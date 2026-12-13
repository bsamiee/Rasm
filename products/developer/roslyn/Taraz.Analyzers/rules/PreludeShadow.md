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

Rename locals, parameters, range variables, and properties that hide an imported `LanguageExt.Prelude` member. Properties implementing an interface or overriding a base member keep their contract names.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` hides `Prelude.{0}`, rename the declaration after what its value holds
```
