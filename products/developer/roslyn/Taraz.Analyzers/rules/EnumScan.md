# [TRZ1108]

Smart enum items scanned for a key, call the generated lookup.

The predicate can read the key once per item. Replacing a changing getter or an indexer with one lookup would change the number of reads.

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
