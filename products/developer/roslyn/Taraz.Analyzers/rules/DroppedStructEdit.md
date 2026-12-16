# [TRZ3048]

Struct method writes a copy, hold the value in a local first.

Calls on in parameters and readonly references can edit defensive copies. For a method with a source body, the analysis looks for a write through the receiver or a call that can mutate it.

## [01]-[REPORTS]

```csharp
curve.PointAtStart.Transform(transform);
static void Shift(in Point3d point, Transform transform) => point.Transform(transform);
```

## [02]-[KEEPS]

```csharp
Point3d start = curve.PointAtStart;
start.Transform(transform);
```
