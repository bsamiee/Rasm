# [TRZ3132]

Collection rebuilt from its entries without its comparer, pass the comparer again.

Constructors, conversions and collection expressions read entries alone, and a call naming no comparer compares keys by default. `MA0002` reports string keys.

## [01]-[REPORTS]

```csharp
Dictionary<Node, int> depths = new(ReferenceEqualityComparer.Instance);
FrozenDictionary<Node, int> frozen = depths.ToFrozenDictionary();
```

## [02]-[KEEPS]

```csharp
Dictionary<Node, int> depths = new(ReferenceEqualityComparer.Instance);
FrozenDictionary<Node, int> frozen = depths.ToFrozenDictionary(depths.Comparer);

Dictionary<string, int> named = depths.ToDictionary(static entry => entry.Key.Name, static entry => entry.Value, StringComparer.Ordinal);
```
