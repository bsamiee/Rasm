# [TRZ2301]

UI or document read in a solver-thread `Process`, run on the UI thread.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                |
| :-----: | :------- | :--------------------- |
|  [01]   | Name     | `UiThreadRead`         |
|  [02]   | Category | `Rhino.Grasshopper`    |
|  [03]   | Severity | Error                  |
|  [04]   | Analyzer | `UiThreadReadAnalyzer` |
|  [05]   | Code fix | None                   |
|  [06]   | Reported | Compilation end        |

## [02]-[REFUSES]

Grasshopper 2 runs component solutions on background threads unless its constructor or a base component's sets `ThreadingState.UiSingleThreaded`, so `Process` reading `RhinoDoc`, an Eto control, or a `RhinoApp` UI member races the UI thread.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` reads {1} inside `Process`, which Grasshopper 2 runs on solver threads, set `Threading = ThreadingState.UiSingleThreaded` in the constructor or read it once in `PreProcess(Solution)`
```
