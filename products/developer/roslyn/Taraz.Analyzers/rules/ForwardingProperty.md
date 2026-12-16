# [TRZ3012]

Forwarding property, read member at its uses.

A linked or otherwise pinned property keeps its declaration even when its getter forwards a public member.

## [01]-[REPORTS]

```csharp
internal sealed class Store(Dictionary<string, int> rows) {
    private int Count => rows.Count;

    internal bool Empty => Count == 0;
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Store(Dictionary<string, int> rows) : IReadOnlyCollection<int> {
    public int Count => rows.Count;

    internal int Total => rows.Count * 2;

    public IEnumerator<int> GetEnumerator() => rows.Values.GetEnumerator();

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}
```
