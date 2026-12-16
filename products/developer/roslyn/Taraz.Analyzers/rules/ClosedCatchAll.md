# [TRZ1101]

Catch-all arm or conditional dispatch over a closed type, union, or smart enum, name every case.

An unguarded null arm already covers null. A partial or empty case list cannot justify removing the fallback. Recursive case discovery stops when it revisits a type.

## [01]-[REPORTS]

```csharp
internal closed record Work {
    internal sealed record Draft(string Text) : Work;
    internal sealed record Guide(string Text) : Work;
}

internal static class Labels {
    internal static string Shown(Work work) => work switch {
        Work.Draft => "draft",
        _ => "other",
    };

    internal static string Kind(Work work) => work switch {
        Work.Draft => "draft",
        Work => "other",
    };
}
```

## [02]-[KEEPS]

```csharp
internal closed record Work {
    internal sealed record Draft(string Text) : Work;
    internal sealed record Guide(string Text) : Work;
}

internal static class Labels {
    internal static string Shown(Work work) => work switch {
        Work.Draft { Text.Length: 0 } => "empty draft",
        Work.Draft => "draft",
        Work.Guide => "guide",
    };

    internal static string Titled(Work work) => work switch {
        Work.Draft draft => draft.Text,
        Work other => Shown(other),
    };
}
```
