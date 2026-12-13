# [TRZ3020]

Enum converted to another enum by member name, map by strategy.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SameNameEnumMapping`            |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SameNameEnumMappingAnalyzer`    |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Switch expressions mapping each member of one enum to the same-named member of another, and `Enum.Parse`, `Enum.TryParse`, or `Enum.GetValues` searches over another enum's member name, restate one enum as another.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` converts to `{1}` by member name, delete the same-named copy, or map through `[MapEnum(EnumMappingStrategy.ByName)]` where both enums stay
```
