# [TRZ2021]

Unset numbers are finite. Validate unset-capable results before arithmetic. `Point3d.DistanceTo` returns zero when either point is unset, so test a closest point before comparing its distance. Exact comparisons and transport through an SDK boundary can use the sentinel deliberately.

## [01]-[REPORTS]

```csharp
static double Offset(double length) => length + RhinoMath.UnsetValue;

static bool Missing(Interval range, double parameter) => double.IsNaN(range.NormalizedParameterAt(parameter));

static bool Near(Mesh mesh, Point3d point, double tolerance) => point.DistanceTo(mesh.ClosestPoint(point)) <= tolerance;
```

## [02]-[KEEPS]

```csharp
static bool Missing(Interval range, double parameter) => !RhinoMath.IsValidDouble(range.NormalizedParameterAt(parameter));

static bool Near(Mesh mesh, Point3d point, double tolerance)
    => mesh.ClosestPoint(point) is { IsValid: true } closest && point.DistanceTo(closest) <= tolerance;
```
