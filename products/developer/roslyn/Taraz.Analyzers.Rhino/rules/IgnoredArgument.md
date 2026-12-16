# [TRZ2036]

Input or output the SDK ignores, set what makes it count or delete it.

## [01]-[REPORTS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: true);
```

## [02]-[KEEPS]

```csharp
static bool Reduced(Mesh mesh, CancellationToken token)
    => mesh.Reduce(new ReduceMeshParameters { DesiredPolygonCount = 500, CancelToken = token }, threaded: false);
```
