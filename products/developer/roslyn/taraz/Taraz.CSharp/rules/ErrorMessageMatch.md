# [TRZ1017]

Failure classified by message text, classify by type or code.

Locals can occur inside their own next interpolation. Search visits each origin once and continues into other holes.

`Compare`, `CompareTo`, and `CompareOrdinal` classify a failure only when their result is tested for equality with 0. Other uses sort text.

Comparisons with `null` or an empty string test whether a message is present, not which failure occurred.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error.Message.Contains("missing", StringComparison.Ordinal);
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();
internal static bool Blank(Error error) => error.Message == "";
```
