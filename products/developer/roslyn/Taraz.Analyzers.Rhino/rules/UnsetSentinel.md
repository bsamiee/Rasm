# [TRZ2021]

Rhino unset sentinel read as absence or validity, test validity.

## [01]-[REPORTS]

```csharp
static bool Missing(double length) => length == RhinoMath.UnsetValue;
```

## [02]-[KEEPS]

```csharp
static bool Missing(double length) => !RhinoMath.IsValidDouble(length);
```
