# [TRZ3102]

Sentinel stands for absence, state absence in the type.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `Sentinel`                       |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SentinelAnalyzer`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Optional parameters encode absence when a conditional returns `null` or `None` for the declared default and preserves the argument otherwise. Declare a nullable or `Option` parameter to carry that distinction directly. Seeds, enum members, and empty prefixes can be ordinary defaults.

Coalesces and `IfNone` or `None` arms yielding empty text encode absence when the result reaches a consumer as a standalone value. Interpolation and concatenation can consume empty fragments directly or through a local used only to build text. Methods that convert an optional value for a host can render empty text at that boundary.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies
```
