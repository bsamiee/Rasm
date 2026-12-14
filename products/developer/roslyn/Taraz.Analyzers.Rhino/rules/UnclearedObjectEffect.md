# [TRZ2020]

Display object effect left set, reset it after the draw.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UnclearedObjectEffect`          |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `UnclearedObjectEffectRule`      |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`DisplayPipelineAttributes` color fade, dither transparency, and diagonal hatch effects persist after a draw callback returns. Capture the effect before changing it and restore it on every exit, or reset the amount to zero when the effect started disabled. Use `finally` for draws that can throw.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}.{1}` leaves amount `{2}` on the display pipeline, restore the earlier state on every exit from the callback
```
