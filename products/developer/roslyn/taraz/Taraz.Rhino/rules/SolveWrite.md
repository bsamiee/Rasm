# [TRZ2310]

Solves can rerun after every upstream change. Rhino document edits a solve reaches can run repeatedly, even when the solver dispatches them to the UI thread. Publish geometry on component outputs and write it during an explicit bake.

## [01]-[REPORTS]

```csharp
internal sealed class Writing(RhinoDoc document) : Component(Nomen.Empty) {
    protected override void Process(IDataAccess access) => _ = document.Objects.AddPoint(Point3d.Origin);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Placing : Component(Nomen.Empty) {
    protected override void Process(IDataAccess access) => access.SetItem(0, Point3d.Origin);
}
```
