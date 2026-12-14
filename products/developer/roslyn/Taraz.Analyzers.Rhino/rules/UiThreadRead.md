# [TRZ2301]

UI or document read in a solver-thread `Process`, run on the UI thread.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `UiThreadRead`              |
|  [02]   | Category | `Rhino.Grasshopper`         |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `UiThreadReadRule`          |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Grasshopper 2 selects the thread for `Process` after `PreProcess`. A write in one constructor branch leaves other construction paths running on solver threads. `SingleThreaded` also uses a solver thread.

Set `ThreadingState.UiSingleThreaded` on the component for every solution that reads live Rhino or Eto state. Marshal a read explicitly when work leaves the UI thread.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread
```
