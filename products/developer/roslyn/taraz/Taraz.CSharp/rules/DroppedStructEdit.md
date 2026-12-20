# [TRZ3048]

Struct mutation on a discarded copy.

A mutation on an `in` parameter, readonly field or readonly reference can change a defensive copy. A property, method result, unboxing conversion or `foreach` iteration variable can supply a temporary copy.

The rule follows writes through method bodies and recognizes framework operations with documented receiver mutations. A `ReceiverEdit` entry in `MemberRoles.txt` or `MemberRoles.<name>.txt` identifies additional methods. Structs that hold native pointers can change the underlying storage through a copy.

## [01]-[REPORTS]

```csharp
curve.PointAtStart.Transform(transform);
static void Shift(in Point3d point, Transform transform) => point.Transform(transform);
```

## [02]-[KEEPS]

```csharp
static void Shift(ref Point3d point, Transform transform) => point.Transform(transform);
```
