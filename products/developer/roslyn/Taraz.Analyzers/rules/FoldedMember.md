# [TRZ3015]

Member with one reader in its assembly, fold it into the reader.

A `const` or `static readonly` field initialized by a literal or a computation of literals keeps its name, and a method group folds as a lambda.

## [01]-[REPORTS]

```csharp
internal static class Limits {
    internal static int Clamp(int value) => Math.Clamp(value, 0, 9);
}

internal static class Client {
    internal static IEnumerable<int> Attempts(int[] values) => values.Select(Limits.Clamp);
}
```

## [02]-[KEEPS]

```csharp
internal static class Limits {
    internal const int Retries = 3;
}

internal static class Client {
    internal static int Attempts() => Limits.Retries + 1;
}
```
