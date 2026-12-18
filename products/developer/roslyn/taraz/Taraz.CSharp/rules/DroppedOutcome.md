# [TRZ3040]

Dropped outcome beside an `out` value read afterward, branch on the outcome.

Reads on a null or default branch remain unchecked. A comparison or pattern the default value decides counts as a check. Parameters named `_` can hold the outcome when later code reads it. A method with a `FilledOutput` row in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt` fills its outputs on failure.

## [01]-[REPORTS]

```csharp
viewport.GetCameraFrame(out Plane frame);
return frame.Origin;
```

## [02]-[KEEPS]

```csharp
return viewport.GetCameraFrame(out Plane frame) ? frame.Origin : Point3d.Unset;

counts.TryGetValue(key, out int count);
return count > 0 ? total / count : 0;
```

Row `M:Grasshopper2.Components.IDataAccess.GetUnitScaling(Rhino.UnitSystem,System.Double@);FilledOutput` keeps:

```csharp
access.GetUnitScaling(UnitSystem.Meters, out double scale);
return length * scale;
```
