# [TRZ2018]

Switching to two-point perspective can adjust the camera location and direction to preserve the view. To keep a specific position, set it on the same viewport after the projection succeeds. A location set on another viewport cannot restore this one.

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
    if (changed) camera.SetCameraLocation(position, true);
    return changed;
}
```
