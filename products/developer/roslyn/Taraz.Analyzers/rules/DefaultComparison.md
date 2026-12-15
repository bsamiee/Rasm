# [TRZ3016]

Type parameter `default` read as absence, return `Option`.

## [01]-[REPORTS]

```csharp
internal static bool Missing<T>(T value) => EqualityComparer<T>.Default.Equals(value, default);
```

## [02]-[KEEPS]

```csharp
internal static bool Missing<T>(T value) where T : class => EqualityComparer<T>.Default.Equals(value, default);
```
