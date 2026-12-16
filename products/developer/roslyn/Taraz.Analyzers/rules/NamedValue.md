# [TRZ3045]

Switch with one arm that always matches, inline or declare the value.

A caller that captures its argument as text observes the entire switch, including the name introduced by its arm.

## [01]-[REPORTS]

```csharp
internal static class Labels {
    internal static string Trimmed(string text) => text switch { var held => held.Trim() };
    internal static int Ignored(int count) => count switch { _ => 1 };
}
```

## [02]-[KEEPS]

```csharp
internal static class Labels {
    internal static int Guarded(int count) => count switch { var held when held > 0 => held, _ => 0 };
    internal static string Typed(object value) => value switch { string text => text, _ => "" };
}
```
