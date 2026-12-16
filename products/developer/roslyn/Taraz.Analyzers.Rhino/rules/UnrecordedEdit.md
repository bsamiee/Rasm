# [TRZ2042]

A viewport control callback runs outside a Rhino command. Call `RunCommand` to perform the edit in `OnRunCommand`, or open an undo record for the document being changed. The record must hold the edit on each path that reaches it.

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

internal sealed class RecordedMarker(Plane plane, RhinoDoc document) : RotationGripUserInterfaceObject(plane, radius: 1.0) {
    protected override void OnMouseDown(MouseState mouse) {
        using RhinoDocUndoRecord record = new(document, "Place marker");
        _ = document.Objects.AddPoint(Point3d.Origin);
    }
}
```
