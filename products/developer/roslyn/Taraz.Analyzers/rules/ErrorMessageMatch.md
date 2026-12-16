# [TRZ1017]

Failure classified by message text, classify by type or code.

A local can occur inside its own next interpolation. The search visits each origin once and continues into the other holes.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error.Message.Contains("missing", StringComparison.Ordinal);
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();
```
