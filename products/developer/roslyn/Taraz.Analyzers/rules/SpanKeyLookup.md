# [TRZ1109]

Smart enum key copied to a string, pass the span.

## [01]-[REPORTS]

```csharp
[SmartEnum<string>]
internal sealed partial class Kind {
    public static readonly Kind Standard = new(nameof(Standard));
}

internal static class Kinds {
    internal static Kind Read(ReadOnlySpan<char> key) => Kind.Get(key.ToString());
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Folded : IEqualityComparer<string> {
    public bool Equals(string? x, string? y) => string.Equals(x, y, StringComparison.OrdinalIgnoreCase);
    public int GetHashCode(string obj) => StringComparer.OrdinalIgnoreCase.GetHashCode(obj);
}

internal sealed class FoldedAccessor : IEqualityComparerAccessor<string> {
    public static IEqualityComparer<string> EqualityComparer { get; } = new Folded();
}

[SmartEnum<string>]
[KeyMemberEqualityComparer<FoldedAccessor, string>]
internal sealed partial class Kind {
    public static readonly Kind Standard = new(nameof(Standard));
}

internal static class Kinds {
    internal static Kind Read(ReadOnlySpan<char> key) => Kind.Get(key.ToString());
}
```
