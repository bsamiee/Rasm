# [TRZ2024]

`RhinoApp.InvokeRequired` reads native main-frame state. Under Rhino.Inside it can return false on a worker without a main frame. A branch that chooses whether to dispatch UI work must test `RhinoApp.IsOnMainThread`. Use the host's Eto dispatcher off the main thread, as `RhinoApp.InvokeOnUiThread` consults the same main-frame flag.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `MainThreadDispatch`             |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `HostModeRule`                   |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Follows the branch controlling a resolved Rhino or Eto dispatch call, including local boolean bindings and early returns. It also reports a Rhino dispatcher called off the main thread when Rhino.Inside is possible. Reading the property without using it for dispatch does not report.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` depends on Rhino's main frame, test `RhinoApp.IsOnMainThread` and dispatch through Eto when off the main thread
```
