# [TRZ3048]

Struct method runs on a dropped copy, hold the value in a local first.

Calls on `in` parameters, readonly fields and readonly references edit defensive copies, and properties, method results and unboxing conversions give temporary ones. Methods with a source body report when they write the receiver or call a method that does. Referenced assemblies expose no body, so a method there reports when it returns nothing or a `bool`, no parameter can take its output, and its struct holds no reference. A `ReceiverEdit` row in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt` adds a method that also edits an argument. Structs holding a native pointer stay silent.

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
