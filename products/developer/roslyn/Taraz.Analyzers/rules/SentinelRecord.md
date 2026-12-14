# [TRZ3103]

Sentinel stands for absence, state absence in the type.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `SentinelRecord`            |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `SentinelRule`              |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Represent missing record members with `Option`, a nullable, or a case holding only the facts its path supplies. The rule traces known missing values such as `Guid.Empty` and `DateTime.MinValue`. A null fallback to `NaN` represents absence. A literal `NaN` can also be input to numeric validation. An empty string is a sentinel when a reader tests the corresponding member for emptiness.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies
```
