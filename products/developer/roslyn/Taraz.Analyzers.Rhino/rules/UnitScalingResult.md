# [TRZ2308]

`GetUnitScaling` result read as a need to scale, apply the factor.

## [01]-[REPORTS]

```csharp
if (access.GetUnitScaling(UnitSystem.Meters, out double scale)) length *= scale;
```

## [02]-[KEEPS]

```csharp
_ = access.GetUnitScaling(UnitSystem.Meters, out double scale);
length *= scale;
```
