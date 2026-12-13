# [TRZ1302]

Mapping method builds or unwraps a result, map success types.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `WrappedMappingResult`           |
|  [02]   | Category | `Code.Mapperly`                  |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `WrappedMappingResultAnalyzer`   |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Mappings in a `[Mapper]` class map success values, so a mapping returning or taking a LanguageExt result or effect, unwrapping one, or throwing moves failure into a layer that only reshapes data.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Mapping method builds or unwraps a result through `{0}`, map success types and call the mapping inside `Map`, `Bind`, or a traversal at the boundary
```
