# [TRZ3018]

State that changes after construction, so write `init`, `readonly`, or `static readonly`.

The analysis distinguishes mutable collection interfaces from immutable list, set, dictionary, stack and queue contracts by symbol. The namespace alone cannot establish mutability.

## [01]-[REPORTS]

```csharp
public sealed class Viewport {
    public double Zoom { get; set; }
    private static int s_count;
}
```

## [02]-[KEEPS]

```csharp
public sealed class Viewport {
    public double Zoom { get; init; }
    private static readonly int s_count;
}
```
