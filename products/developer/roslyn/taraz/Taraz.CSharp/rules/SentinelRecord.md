# [TRZ3103]

Sentinel stands for absence, state absence in the type.

Assigning a parameter to a different object in the constructor does not store that parameter on the record being constructed.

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
