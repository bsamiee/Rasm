# [TRZ2036]

Choose the overload and options that use the supplied values. The `Mesh.Reduce` overload with inline cancellation and progress always runs unthreaded. The `ReduceMeshParameters` overload uses those observers in unthreaded mode.

Rhino reads explicit rail parameters on the legacy sweep path. Mesh splitting and boolean reports require their respective request flags before the operation.

Read overlap intervals and second endpoints on overlap events. Pass the projection plane to `ClosedCurveOrientation` when the curve was projected to World YZ or World ZX.

## [01]-[REPORTS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: true);
```

## [02]-[KEEPS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token });
```
