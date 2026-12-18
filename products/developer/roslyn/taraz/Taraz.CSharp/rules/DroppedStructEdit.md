# [TRZ3048]

Struct method writes a copy, hold the value in a local first.

Calls on `in` parameters, readonly fields and readonly references edit defensive copies, and properties, method results and unboxing conversions give temporary ones. Methods with a source body report when they write the receiver or call a method that does. Referenced assemblies expose no body, so their methods report only from a fixed list of .NET, Eto and RhinoCommon struct edits. Structs holding a native pointer stay silent.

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
