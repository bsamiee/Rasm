# [TRZ2302]

`StartWait` on the UI thread, call `Start` or move it to a pool thread.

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
