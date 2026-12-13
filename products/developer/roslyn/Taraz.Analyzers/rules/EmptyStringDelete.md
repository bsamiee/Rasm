# [TRZ2016]

Empty string written to a string table, call `Delete`.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `EmptyStringDelete`              |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `EmptyStringDeleteAnalyzer`      |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`StringTable` and `File3dmStringTable` keep an entry `SetString` writes as empty or null, so absence goes through `Delete`.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}.SetString` writes `{1}` in place of `Delete`, call `{0}.Delete(<key>)` or `{0}.Delete(<section>, <entry>)` for an absent value and `SetString` for a present one
```
