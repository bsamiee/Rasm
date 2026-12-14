# [TRZ2019]

Result compared with one failure code, test the sign.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SingleFailureCode`              |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SingleFailureCodeRule`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Mesh.CollapseFacesByEdgeLength` returns `-1` or `-2` for failure and a count for success, so an equality test against one code misses the other.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` result compared with `{1}` reads the other negative failure code as success, test `<result> >= 0` for success and `<result> < 0` for failure
```
