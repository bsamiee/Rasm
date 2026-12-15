# [TRZ2304]

Input geometry changed in place, change a duplicate.

## [01]-[REPORTS]

```csharp
access.GetItem(0, out Curve curve);
curve.Translate(1.0, 0.0, 0.0);
```

## [02]-[KEEPS]

```csharp
access.GetItem(0, out Curve curve);
Curve moved = curve.DuplicateCurve();
moved.Translate(1.0, 0.0, 0.0);
```
