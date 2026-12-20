# [TNETS0006]

Suppresses `CA1508` on switch arms over a union and direct tests for a declared case of a native union.

Case tests read the value held by the union. Dataflow analysis can read the test as always matching. Tuple arms qualify when they test a union element.

## [01]-[SUPPRESSES]

```csharp
public union Source(string, int);

internal static class Sources {
    internal static bool HasText(Source source) => source is string text && text.Length > 0;

    internal static bool Stated(Source source, bool fallback) => source switch {
        string text => text.Length > 0,
        int => fallback,
    };
}
```

## [02]-[KEEPS]

```csharp
internal static class Reads {
    internal static int Length(string text) => text.Length > 0 && text is not null ? text.Length : 0;
}
```
