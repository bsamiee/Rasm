# [TRZ2022]

`RhinoDoc.DeleteRhinoObject` runs its handlers as event watchers. `RhinoApp.RunScript` throws an `ApplicationException` from a watcher, including when a command has `Style.ScriptRunner`.

Queue the command from the watcher and run it once from `RhinoApp.Idle` after the watcher returns.
