# [TRZ2025]

Rhino batch mode has a main window and no user to dismiss a modal dialog. Use `RhinoApp.IsRunningUnattended` to skip the prompt in both batch and headless runs.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UnattendedDialog`               |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `HostModeRule`                   |
|  [05]   | Code fix | `RhinoCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Reports resolved Eto and Grasshopper modal calls guarded against only one of those modes. Guards against both modes suffice. Check the mode where a deferred delegate runs.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` can block in an unattended run, guard the modal call with `RhinoApp.IsRunningUnattended`
```
