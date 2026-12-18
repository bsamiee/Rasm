# [TRZ2302]

`SolutionServer.StartWait` solves on its calling thread. Commands, dispatched callbacks, Eto control events, and `Process` of a `ThreadingState.UiSingleThreaded` component run on the UI thread. Call `Start` there or move the wait to a pool thread.

## [01]-[REPORTS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
    server.StartWait();
    return Result.Success;
}
```

## [02]-[KEEPS]

```csharp
protected override Result RunCommand(RhinoDoc doc, RunMode mode) {
    _ = server.Start();
    return Result.Success;
}
```
