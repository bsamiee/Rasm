# [TRZ2022]

`RhinoDoc.DeleteRhinoObject` runs its handlers as event watchers. `RhinoApp.RunScript` throws an `ApplicationException` from a watcher, including when a command has `Style.ScriptRunner`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `ScriptInEventWatcher`      |
|  [02]   | Category | `Rhino.RhinoCommon`         |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `ScriptRunnerRule`          |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Queue the command from the watcher and run it once from `RhinoApp.Idle` after the watcher returns.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`RhinoApp.RunScript` runs in `{0}`, where Rhino refuses scripts. Enqueue it for `RhinoApp.Idle`.
```
