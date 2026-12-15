# [TRZ3127]

Clamp to a type's bounds before a cast, call `CreateSaturating`.

## [01]-[REPORTS]

```csharp
int count = (int)Math.Clamp(total, int.MinValue, int.MaxValue);
```

## [02]-[KEEPS]

```csharp
int channel = (int)Math.Clamp(total, 0, 255);
```
