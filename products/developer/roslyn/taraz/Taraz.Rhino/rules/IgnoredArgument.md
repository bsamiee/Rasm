# [TRZ2036]

Choose the overload and options that use the supplied values. The `Mesh.Reduce` overload with inline cancellation and progress always runs unthreaded. The `ReduceMeshParameters` overload uses those observers in unthreaded mode.

Rhino reads explicit rail parameters on the legacy sweep path. Mesh splitting and boolean reports require their respective request flags before the operation.

Read overlap intervals and second endpoints on overlap events. Pass the projection plane to `ClosedCurveOrientation` when the curve was projected to World YZ or World ZX.

Compare point locations directly. A point's `DataCRC` can stay the same after a move. `File3dmObjectTable.Add` and the custom point constructor copy the coordinates of a point, so attach user data to the stored geometry.

Register a plug-in's managed user data classes before reading the archive and retrieve them with `UserData.Find`. `TryReadUserData` opens an archive for an unknown class only.

Read the resulting viewport mode or hidden detail set to check an override. The setter can return `false` on a successful first insertion.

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
