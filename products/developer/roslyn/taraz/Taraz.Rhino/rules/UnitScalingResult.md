# [TRZ2308]

Both Rhino 9.4 `IDataAccess.GetUnitScaling` overloads return `true` when the output factor equals 1. The diagnostic reports multiplication by that factor when the surrounding control flow proves the factor is 1, through local copies of the factor and the result.

## [01]-[REPORTS]

```csharp
if (access.GetUnitScaling(UnitSystem.Meters, out double scale)) length *= scale;
```

## [02]-[KEEPS]

```csharp
if (!access.GetUnitScaling(UnitSystem.Meters, out double scale)) length *= scale;
```

```csharp
_ = access.GetUnitScaling(UnitSystem.Meters, out double scale);
length *= scale;
```
