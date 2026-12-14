# [TRZ2018]

Camera located before a two-point projection, locate it after.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `LocationBeforeTwoPoint`         |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `LocationBeforeTwoPointRule`     |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`ViewportInfo` and `RhinoViewport` move the camera to the target height when the projection changes to two-point perspective, discarding the location set before it.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}.ChangeToTwoPointPerspectiveProjection` levels an earlier camera location to target height, call `SetCameraLocation` or `SetCameraLocations` after the projection change
```
