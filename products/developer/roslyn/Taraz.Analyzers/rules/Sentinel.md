# [TRZ3102]

Sentinel stands for absence, state absence in the type.

## [01]-[REPORTS]

```csharp
internal static int Measured(string? text) => (text ?? "").Length;

internal static Guid? Key(Guid key = default) => key == default ? null : key;
```

## [02]-[KEEPS]

```csharp
internal static string Bracketed(string? text) => $"[{text ?? ""}]";

internal static uint Seeded(uint seed = 42) => seed;
```
