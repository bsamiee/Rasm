# [TRZ2035]

Unsubscribe the delegate that was registered. Removing a different method or a separately written lambda from the same event leaves the original subscription in place.

## [01]-[REPORTS]

```csharp
internal sealed class Watcher : IDisposable {
    internal Watcher() => RhinoDoc.SelectObjects += Selected;

    public void Dispose() => RhinoDoc.SelectObjects -= Ignored;

    private void Selected(object? sender, RhinoObjectSelectionEventArgs e) { }

    private void Ignored(object? sender, RhinoObjectSelectionEventArgs e) { }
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
