# [TRZ2021]

Rhino unset sentinel read as absence or validity, test validity.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UnsetSentinel`                  |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `UnsetSentinelRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`RhinoMath.UnsetValue`, `UnsetSingle`, `UnsetIntIndex`, and the `Unset` members of RhinoCommon geometry types represent absence. Decode the result where Rhino returns it and keep the resulting option until lowering to Rhino. Use `RhinoMath.IsValidDouble`, `RhinoMath.IsValidSingle`, `IsValid` on geometry values, or `ComponentIndex.IsUnset()` where the SDK exposes a validity predicate. A raw integer index has no equivalent predicate, so compare with the documented sentinel at the API boundary. An argument passed to a validator is allowed.

`Interval.ParameterAt`, `Vector3d.VectorAngle`, and their like answer invalid input with the finite `-1.23432101234321E+308`, so `double.IsNaN` is false and `double.IsFinite` true for it. `RhinoMath.IsValidDouble` refuses it.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads `{1}` as {2}, decode Rhino absence at the boundary and carry it through `Option`
```
