# [TRZ1101]

Catch-all arm or conditional dispatch over a closed type, union, or smart enum, name every case.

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
}
```
