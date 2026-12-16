# [TRZ2310]

A solve can run again after every upstream change. A Rhino document edit reached during the solve can therefore run repeatedly, even when the solver dispatches it to the UI thread. Publish geometry on the component outputs and write it during an explicit bake.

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
