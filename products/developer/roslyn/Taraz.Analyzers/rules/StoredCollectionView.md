# [TRZ3118]

Copy or view of a held collection that drifts from it, so derive it from the collection at each use.

## [01]-[REPORTS]

```csharp
private readonly List<Point3d> _points = [];
private readonly Point3d[] _snapshot = _points.ToArray();
```

## [02]-[KEEPS]

```csharp
public sealed class Path(IEnumerable<Point3d> points) {
    private readonly Point3d[] _points = points.ToArray();
}
```
