# [TRZ2026]

Successful plug-in load can return an empty ID.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `LoadedPlugInId`                 |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `LoadedPlugInIdRule`             |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`PlugIn.LoadPlugIn(path, out id)` can succeed while leaving `id` empty. Check the ID before returning it. Look up the installed plug-in using `PlugIn.IdFromPath` and handle absence if that lookup also returns `Guid.Empty`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Validate `{0}` or recover it through `PlugIn.IdFromPath` because the path load can succeed with an empty ID
```
