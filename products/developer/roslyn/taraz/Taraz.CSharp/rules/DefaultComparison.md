# [TRZ3016]

Type parameter `default` read as absence, state absence in the result of its producer.

Calls through `IEqualityComparer` or `IComparer` can use `default(T)` as a sentinel. Analysis follows each supplied value back to its origins.

## [01]-[REPORTS]

```csharp
internal static bool Missing<T>(T value) => EqualityComparer<T>.Default.Equals(value, default);
```

## [02]-[KEEPS]

```csharp
internal static bool Missing<T>(T value) where T : class => EqualityComparer<T>.Default.Equals(value, default);
```
