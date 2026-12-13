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

User mappings in a `[Mapper]` class returning a member path of their one parameter restate what `MapProperty` states on the generated mapping.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Mapping method returns source member path `{0}`, replace the method and its `Use` reference with `[MapProperty(nameof(@<source>.<path>), nameof(<target>.<member>))]`
```
