# [TRZ1303]

Explicit property mapping repeats Mapperly’s naming convention.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `RedundantMemberMapping`         |
|  [02]   | Category | `Code.Mapperly`                  |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `RedundantMemberMappingRule`     |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Remove a direct `MapProperty` attribute when the effective naming strategy already selects the same source and target members. Keep mappings with explicit conversions, competing names, or methods that need a different mapping policy.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the names of the mapped members.

```text
Mapperly already maps `{0}` to `{1}` by name, remove the explicit mapping
```
