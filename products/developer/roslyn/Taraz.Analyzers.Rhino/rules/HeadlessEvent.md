# [TRZ2044]

Static document event beside headless documents, watch them through `EventWatcher`.

## [01]-[REPORTS]

```csharp
internal sealed class Batch {
    internal RhinoDoc Opened() {
        RhinoDoc.AddRhinoObject += Counted;
        return RhinoDoc.CreateHeadless(null);
    }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Batch {
    private readonly EventWatcher _watcher = new(includeHeadlessDocuments: true);

    internal RhinoDoc Opened() {
        _watcher.AddRhinoObject += Counted;
        return RhinoDoc.CreateHeadless(null);
    }
}
```
