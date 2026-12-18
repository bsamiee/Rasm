# [TRZ1108]

Smart enum items scanned for a key, call the generated lookup.

Predicates can read the key once per item, and replacing a changing getter or indexer with one lookup changes the read count.

## [01]-[REPORTS]

```csharp
[SmartEnum<string>]
internal sealed partial class Kind {
    public static readonly Kind Standard = new(nameof(Standard));
}

internal static class Kinds {
    internal static Kind Read(string key) => Kind.Items.First(kind => string.Equals(kind.Key, key, StringComparison.OrdinalIgnoreCase));
}
```

## [02]-[KEEPS]

```csharp
[SmartEnum<string>]
internal sealed partial class Kind {
    public static readonly Kind Standard = new(nameof(Standard), rate: 0.5m);

    internal decimal Rate { get; }
}

internal static class Kinds {
    internal static Kind Cheapest(decimal rate) => Kind.Items.First(kind => kind.Rate == rate);
}
```
