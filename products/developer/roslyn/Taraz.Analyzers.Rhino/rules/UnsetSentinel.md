# [TRZ2021]

Unset numbers are finite. Validate unset-capable results before arithmetic. Exact comparisons and transport through an SDK boundary can use the sentinel deliberately.

## [01]-[REPORTS]

```csharp
static double Offset(double length) => length + RhinoMath.UnsetValue;

static bool Missing(Interval range, double parameter) => double.IsNaN(range.NormalizedParameterAt(parameter));
```

## [02]-[KEEPS]

```csharp
static bool Missing(Interval range, double parameter) => !RhinoMath.IsValidDouble(range.NormalizedParameterAt(parameter));
```
