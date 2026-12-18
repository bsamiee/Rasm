# [TRZ3103]

Sentinel stands for absence, state absence in the type.

Members report once code tests them against their stand-in value. Collapsing a nullable or an option into such a member counts as storing one.

## [01]-[REPORTS]

```csharp
internal sealed record Entry(Guid Key);

internal static Entry Blank() => new(Guid.Empty);

internal static bool Known(Entry entry) => entry.Key != Guid.Empty;
```

## [02]-[KEEPS]

```csharp
internal sealed record Entry(Guid Key);

internal static Entry Fresh() => new(Guid.NewGuid());
```
