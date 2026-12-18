# [TRZ3129]

Compared value holds a collection that compares by reference, hold one that compares its elements.

Records and tuples compare members through default comparers, and arrays and framework collections compare by identity. Types no code compares keep their arrays.

## [01]-[REPORTS]

```csharp
internal sealed record Key(string Name, ImmutableArray<int> Sizes);

internal static bool Unchanged(Key last, Key next) => last == next;
```

## [02]-[KEEPS]

```csharp
internal sealed record Row(string Name, int[] Cells);

internal static int Total(Row row) => row.Cells.Sum();

internal sealed record Key(string Name, ImmutableArray<int> Sizes) {
    public bool Equals(Key? other) => other is not null && Name == other.Name && Sizes.SequenceEqual(other.Sizes);
    public override int GetHashCode() => HashCode.Combine(Name, Sizes.Length);
}

internal static bool Unchanged(Key last, Key next) => last == next;
```
