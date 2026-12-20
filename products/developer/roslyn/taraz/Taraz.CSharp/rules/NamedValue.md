# [TRZ3045]

Inline a single unconditional switch arm when its result reads the subject first and once. Keep the binding when the arm repeats, delays, mutates or captures the value.

Callers capturing their argument as text observe the whole switch with each name its arm introduces.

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
