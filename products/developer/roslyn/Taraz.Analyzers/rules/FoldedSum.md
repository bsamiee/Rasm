# [TRZ3122]

Fold restates a sum, call `Sum`.

Checked integer sums can add the item to the running total on either side. Selectors must stay independent of the total.

## [01]-[REPORTS]

```csharp
internal static class Totals {
    internal static decimal Total(Seq<decimal> values) => values.Fold(0m, static (sum, item) => sum + item);
}
```

## [02]-[KEEPS]

```csharp
internal static class Totals {
    internal static int Wrapping(IEnumerable<int> values) => values.Aggregate(0, static (sum, item) => unchecked(sum + item));
    internal static float Single(IEnumerable<float> values) => values.Aggregate(0f, static (sum, item) => sum + item);
}
```
