# [TRZ2005]

`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ScriptRunner`                   |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ScriptRunnerAnalyzer`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Compilation end                 |

## [02]-[REFUSES]

`Command.RunCommand` and the functions it calls need `Style.ScriptRunner` to run a script synchronously. A handler scheduled for `RhinoApp.Idle` runs after the command returns.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`
```
