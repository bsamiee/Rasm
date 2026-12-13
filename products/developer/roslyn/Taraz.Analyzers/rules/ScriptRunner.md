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
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Command` subclasses calling `RhinoApp.RunScript` outside an event handler they subscribe declare `Style.ScriptRunner` in `[CommandStyle]`, as Rhino runs a script from a running command only under that style.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`
```
