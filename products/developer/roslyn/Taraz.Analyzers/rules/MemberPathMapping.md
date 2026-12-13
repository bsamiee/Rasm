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

Use `MapProperty` when an explicit whole-source mapping reads a member path of the type and nullability the target expects. The diagnostic follows local bindings back to the input and shows the full member path. Keep mappings that change null handling, apply a conversion, or serve as the default for a type pair.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Mapping method returns source member path `{0}`, use `MapProperty` to state the full source path on the generated mapping
```
