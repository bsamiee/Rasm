# [TRZ3103]

Sentinel stands for absence, state absence in the type.

## [01]-[REPORTS]

```csharp
internal sealed record Entry(Guid Key);

internal static Entry Blank() => new(Guid.Empty);
```

## [02]-[KEEPS]

```csharp
internal sealed record Entry(Guid Key);

internal static Entry Fresh() => new(Guid.NewGuid());
```
