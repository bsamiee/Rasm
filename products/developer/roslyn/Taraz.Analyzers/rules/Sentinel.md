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

Absence is `Option`, a nullable, or a case holding only the facts its path supplies. Record members receive no sentinel (`Guid.Empty`, `DateTime.MinValue`, `NaN`, an empty string a reader compares), no optional parameter defaults to a constant of its own type or owner or to `default` of a value `Option` holds, and no coalesce, `IfNone`, or `None` arm yields an empty string for absence, outside a method whose whole body converts its one `Option` parameter for a host.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies
```
