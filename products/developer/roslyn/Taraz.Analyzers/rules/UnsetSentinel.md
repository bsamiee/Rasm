# [TRZ2021]

Rhino unset sentinel read as absence or validity, test validity.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UnsetSentinel`                  |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `UnsetSentinelAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`RhinoMath.UnsetValue`, `UnsetSingle`, `UnsetIntIndex`, and the `Unset` members of RhinoCommon geometry types stand for no value inside RhinoCommon, so a parameter default, fallback, or equality test with one restates a validity test the type states.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads `{1}` as {2}, test `RhinoMath.IsValidDouble`, `RhinoMath.IsValidSingle`, `<value>.IsValid`, or `<index>.IsUnset()`, and state absence through `Option`, `Some(<value>).Filter(<test>)`
```
