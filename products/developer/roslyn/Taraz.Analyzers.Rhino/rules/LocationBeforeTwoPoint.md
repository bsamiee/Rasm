# [TRZ2018]

Camera located before a two-point projection, locate it after.

## [01]-[REPORTS]

```csharp
static bool Level(RhinoViewport camera, Point3d position) {
    camera.SetCameraLocation(position, true);
    return camera.ChangeToTwoPointPerspectiveProjection(10);
}
```

## [02]-[KEEPS]

```csharp
static bool Level(RhinoViewport camera, Point3d position) {
    bool changed = camera.ChangeToTwoPointPerspectiveProjection(10);
    camera.SetCameraLocation(position, true);
    return changed;
}
```
