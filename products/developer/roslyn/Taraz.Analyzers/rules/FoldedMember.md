# [TRZ3015]

Member with one reader in its assembly, fold it into the reader.

## [01]-[REPORTS]

```csharp
internal static class Limits {
    internal const int Retries = 3;
}

internal static class Client {
    internal static int Attempts() => Limits.Retries + 1;
}
```

## [02]-[KEEPS]

```csharp
internal static class Limits {
    internal static int Clamp(int value) => Math.Clamp(value, 0, 9);
}

internal static class Client {
    internal static IEnumerable<int> Attempts(int[] values) => values.Select(Limits.Clamp);
}
```
