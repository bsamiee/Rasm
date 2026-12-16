# [TRZ2310]

Rhino document written from `Process`, bake it.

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
