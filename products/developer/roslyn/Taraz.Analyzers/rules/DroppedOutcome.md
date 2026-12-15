# [TRZ3040]

Dropped outcome beside an `out` value read afterward, branch on the outcome.

## [01]-[REPORTS]

```csharp
viewport.GetCameraFrame(out Plane frame);
return frame.Origin;
```

## [02]-[KEEPS]

```csharp
return viewport.GetCameraFrame(out Plane frame) ? frame.Origin : Point3d.Unset;

access.GetUnitScaling(UnitSystem.Meters, out double scale);
return length * scale;
```
