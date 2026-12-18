# [TRZ3127]

Clamp to a type's bounds before a cast, call `CreateSaturating`.

Sources must represent both destination bounds. Only clamps to the whole destination range express a saturating conversion, and unsigned sources need the upper bound alone.

## [01]-[REPORTS]

```csharp
int count = (int)Math.Clamp(total, int.MinValue, int.MaxValue);
byte channel = (byte)long.Clamp(total, byte.MinValue, byte.MaxValue);
uint size = (uint)Math.Min(length, uint.MaxValue);
```

## [02]-[KEEPS]

```csharp
int channel = (int)Math.Clamp(total, 0, 255);
```
