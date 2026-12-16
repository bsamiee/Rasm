# [TRZ3033]

Quantity built for its scalar value alone, read the value with `As`.

The quantity and scalar overloads must take the same parameter types after generic substitution. This includes `UnitSystem` and explicit converters. A derived converter may change the scalar operation.

## [01]-[REPORTS]

```csharp
QuantityValue width = length.ToUnit(unit).Value;
```

## [02]-[KEEPS]

```csharp
Length converted = length.ToUnit(unit);
```
