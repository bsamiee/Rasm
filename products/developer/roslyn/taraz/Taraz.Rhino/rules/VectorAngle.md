# [TRZ2040]

Use `Vector3d.VectorAngle` for the angle between directions with Rhino's failure contract. It unitizes copies of both vectors, returns `RhinoMath.UnsetValue` if either fails to unitize, and clamps the dot product before taking its arc cosine.

## [01]-[REPORTS]

```csharp
Vector3d first = a;
Vector3d second = b;
double angle;
angle = first.Unitize() && second.Unitize()
    ? Math.Acos(Math.Clamp(first * second, -1d, 1d))
    : RhinoMath.UnsetValue;
return angle;
```

## [02]-[KEEPS]

```csharp
double angle = Vector3d.VectorAngle(first, second);
double arc = Math.Acos(first * second);
```
