# [TRZ3127]

Clamp to a type's bounds before a cast, call `CreateSaturating`.

The source must represent both destination bounds. Only a clamp to the complete destination range expresses a saturating conversion.

## [01]-[REPORTS]

```csharp
int count = (int)Math.Clamp(total, int.MinValue, int.MaxValue);
byte channel = (byte)long.Clamp(total, byte.MinValue, byte.MaxValue);
```

## [02]-[KEEPS]

```csharp
int channel = (int)Math.Clamp(total, 0, 255);
```
