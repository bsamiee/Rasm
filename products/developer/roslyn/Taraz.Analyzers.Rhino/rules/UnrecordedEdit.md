# [TRZ2042]

Document written from a viewport control input, write it in `OnRunCommand`.

## [01]-[REPORTS]

```csharp
internal sealed class Marker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, radius: 1.0) {
    protected override void OnMouseDown(MouseState mouse) => _ = document.Objects.AddPoint(Point3d.Origin);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Marker(Plane plane) : RotationGripUserInterfaceObject(plane, radius: 1.0) {
    protected override void OnMouseDown(MouseState mouse) => RunCommand(mouse);

    protected override Result OnRunCommand(RhinoDoc doc, RunMode mode, MouseState mouse)
        => doc.Objects.AddPoint(Point3d.Origin) == Guid.Empty ? Result.Failure : Result.Success;
}
```
