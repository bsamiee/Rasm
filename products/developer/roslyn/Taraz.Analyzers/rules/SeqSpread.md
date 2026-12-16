# [TRZ1005]

`Seq` accumulator copied per step, call `Add` or `Cons`.

The rewrite applies to an executable accumulation. A caller that captures the original collection expression keeps its text.

## [01]-[REPORTS]

```csharp
internal static Seq<int> Doubled(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => [.. held, value * 2]);
internal static Seq<int> Reversed(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => [value, .. held]);
```

## [02]-[KEEPS]

```csharp
internal static Seq<int> Joined(Seq<int> head, int tail) => [.. head, tail];
```
