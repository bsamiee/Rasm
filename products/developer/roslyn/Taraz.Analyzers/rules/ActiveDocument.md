# [TRZ2004]

`ActiveDoc` read in a member Rhino passes a document, read the parameter.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `ActiveDocument`                 |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `ActiveDocumentAnalyzer`         |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Overrides of RhinoCommon and Grasshopper 2 members with a `RhinoDoc` parameter read it in place of `RhinoDoc.ActiveDoc`, outside comparisons and functions that run later.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`RhinoDoc.ActiveDoc` can differ from document `{0}` Rhino runs this member for, write `{0}`
```
