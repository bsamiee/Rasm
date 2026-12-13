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

An optional parameter encodes absence when a conditional compares its value with the declared default, returns `null` or `None` for that match, and preserves the parameter on the other arm. Declare a nullable or `Option` parameter to carry that distinction directly. A seed, enum member, or empty prefix can be an ordinary default.

A coalesce, `IfNone`, or `None` arm yielding empty text encodes absence. Text interpolation and a method dedicated to converting an optional value for a host can render the empty string at that boundary.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies
```
