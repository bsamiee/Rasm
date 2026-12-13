# [TRZ1301]

Mapping method returns a source member path, map the property.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `MemberPathMapping`              |
|  [02]   | Category | `Code.Mapperly`                  |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `MemberPathMappingAnalyzer`      |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Declare a source member path through `MapProperty` when an explicit member mapping only reads that path. Keep mappings used by type pair.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Mapping method returns source member path `{0}`, use `MapProperty` to state the full source path on the generated mapping
```
