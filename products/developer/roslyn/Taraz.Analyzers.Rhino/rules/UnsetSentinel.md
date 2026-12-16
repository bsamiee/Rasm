# [TRZ2021]

An unset number is finite. Validate an unset-capable result before doing arithmetic on it. Exact comparisons and transport through an SDK boundary can deliberately use the sentinel.

## [01]-[REPORTS]

```csharp
static double Offset(double length) => length + RhinoMath.UnsetValue;

static bool Missing(Interval range, double parameter) => double.IsNaN(range.NormalizedParameterAt(parameter));
```

## [02]-[KEEPS]

```csharp
static bool Missing(Interval range, double parameter) => !RhinoMath.IsValidDouble(range.NormalizedParameterAt(parameter));
```
