# [TRZ3103]

Sentinel stands for absence, state absence in the type.

Members report once code tests them against their stand-in value. Collapsing a nullable or an option into such a member counts as storing one.

Empty text and `NaN` are values of their own, so each counts only as the fallback of a missing value.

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

internal sealed record Edit(int Start, int Length, string Text) {
    internal bool Deletes => Text is "";
}

internal static Edit Deletion(int start, int length) => new(start, length, "");
```
