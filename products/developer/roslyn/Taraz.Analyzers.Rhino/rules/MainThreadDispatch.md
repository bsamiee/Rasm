# [TRZ2024]

`RhinoApp.InvokeRequired` reads native main-frame state. Under Rhino.Inside it can return false on a worker without a main frame. A branch that chooses whether to dispatch UI work must test `RhinoApp.IsOnMainThread`. Use the host's Eto dispatcher off the main thread, as `RhinoApp.InvokeOnUiThread` consults the same main-frame flag.

Follows the branch controlling a resolved Rhino or Eto dispatch call, including local boolean bindings and early returns. It also reports a Rhino dispatcher called off the main thread when Rhino.Inside is possible. Reading the property without using it for dispatch does not report.
