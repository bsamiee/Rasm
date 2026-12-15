# [TRZ2035]

Instance handler left on a static Rhino event, remove it when the instance ends.

## [01]-[REPORTS]

```csharp
internal sealed class Watcher : IDisposable {
    internal Watcher() => RhinoDoc.SelectObjects += Selected;

    public void Dispose() { }

    private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Watcher : IDisposable {
    internal Watcher() => RhinoDoc.SelectObjects += Selected;

    public void Dispose() => RhinoDoc.SelectObjects -= Selected;

    private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }
}
```
