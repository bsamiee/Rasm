# [TRZ3048]

Struct method writes a copy, hold the value in a local first.

## [01]-[REPORTS]

```csharp
curve.PointAtStart.Transform(transform);
```

## [02]-[KEEPS]

```csharp
Point3d start = curve.PointAtStart;
start.Transform(transform);
```
