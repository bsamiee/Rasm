# [TRZ2008]

macOS-breaking member outside a platform guard, guard or replace it.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `MacGuard`                       |
|  [02]   | Category | `Rhino.RhinoCommon`              |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `MacGuardAnalyzer`               |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Members that break Rhino on macOS run after a platform test that excludes macOS, or in members and assemblies whose platform attributes exclude it.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` runs on macOS, where it {1}, {2}
```
