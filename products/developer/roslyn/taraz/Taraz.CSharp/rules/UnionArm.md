# [TRZS1508]

Suppresses `CA1508` on switch arms over a union.

Arms testing a union read the value it holds. Dataflow analysis follows the union itself and reads the arm as always matching. Tuple arms qualify when they test a union element.

## [01]-[SUPPRESSES]

```csharp
public union Source(string, int);

internal static class Sources {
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
