# [TRZ3033]

Quantity built for its scalar value alone, read the value with `As`.

Quantity and scalar overloads must take the same parameter types after generic substitution, `UnitSystem` and explicit converters included. Derived converters can change the scalar operation.

## [01]-[REPORTS]

```csharp
QuantityValue width = length.ToUnit(unit).Value;
```

## [02]-[KEEPS]

```csharp
Length converted = length.ToUnit(unit);
```
