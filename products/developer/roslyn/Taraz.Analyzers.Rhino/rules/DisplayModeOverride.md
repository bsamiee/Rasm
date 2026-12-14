# [TRZ2007]

`SetDisplayModeOverride` result read, discard through `_ =`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DisplayModeOverride`            |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DisplayModeOverrideRule`        |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`ObjectAttributes.SetDisplayModeOverride` results go to a discard or an expression statement.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` returns false after storing the override, discard its result with `_ =`
```
