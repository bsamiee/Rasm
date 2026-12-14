# [TRZ2015]

Undo record serial discarded, pass it to `EndUndoRecord`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `DiscardedUndoSerial`            |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `DiscardedUndoSerialRule`        |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`RhinoDoc.BeginUndoRecord` returns the serial `EndUndoRecord` closes, so a discarded serial leaves the record open.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` discards the undo record serial `EndUndoRecord` takes, hold it and pass it to `EndUndoRecord` on every exit through `use(<begin>, <end>)` or a `finally`
```
