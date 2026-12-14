# [TRZ2023]

`InstanceDefinition.Index` identifies a row in its owning document. `ObjectTable.AddInstanceObject` interprets the number in the destination document, where the same row may hold another definition.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ForeignInstanceIndex`           |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ForeignInstanceIndexRule`       |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Resolve the definition's ID in the destination table and use the resulting index. If that ID is absent, bring the definition into the destination before placing an instance.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` passes an instance definition index from a different document, resolve the definition by ID in the destination table before placing it
```
