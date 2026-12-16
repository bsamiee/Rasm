# [TRZ3016]

Type parameter `default` read as absence, return `Option`.

A call through `IEqualityComparer` or `IComparer` can still use `default(T)` as a sentinel. The rule follows the supplied value back to its origins.

## [01]-[REPORTS]

```csharp
internal static bool Missing<T>(T value) => EqualityComparer<T>.Default.Equals(value, default);
```

## [02]-[KEEPS]

```csharp
internal static bool Missing<T>(T value) where T : class => EqualityComparer<T>.Default.Equals(value, default);
```
