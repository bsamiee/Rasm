# [TRZ2028]

Geometry call's success dropped while its `out` value is read, test it.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DroppedGeometry`                |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DroppedGeometryRule`            |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Calls of `Rhino.Geometry` used as a statement or assigned to `_` that return `bool` and write a number, point, vector, plane, or transform a later expression reads. `Curve.ClosestPoint`, `Surface.FrameAt`, and `Transform.GetQuaternion` return false on failure and leave a zero or unset value in the argument.

Classifiers writing `bool` arguments (`Mesh.IsManifold`) stay silent, as their return value is one more answer.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` returns false without computing `{1}`, test it before reading `{1}`
```
