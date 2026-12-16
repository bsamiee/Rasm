# [TRZ3102]

Sentinel stands for absence, state absence in the type.

Both a negated comparison and an `is not` pattern can decode an optional default as absence. The branch that carries the input must preserve it.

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
