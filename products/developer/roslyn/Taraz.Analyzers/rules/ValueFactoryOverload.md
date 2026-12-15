# [TRZ3013]

Overloads take a value and its factory, keep one overload.

## [01]-[REPORTS]

```csharp
internal static int Fold<T>(T seed, Func<T, int> read) => read(seed);
internal static int Fold<T>(Func<T> make, Func<T, int> read) => read(make());
```

## [02]-[KEEPS]

```csharp
internal static int Fold<T>(T seed, Func<T, int> read) => read(seed);
internal static int Fold<T>(Func<int, T> make, Func<T, int> read) => read(make(0));
```
