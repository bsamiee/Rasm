# [TRZ3012]

Forwarding property, read member at its uses.

Linked or otherwise pinned properties keep their declaration even when their getter forwards a public member.

Internal members stay when their assembly grants internals to a friend, unless MSBuild property `TestAssemblyName` names that friend. Forwards to public members report in either case.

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
