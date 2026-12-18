# [TRZ1005]

Accumulator copied into a new collection on every step costs quadratic time, so grow a `Seq` with `Add` or `Cons` and assemble other collections once.

Folds name their state by type, so `FoldBack` and monadic folds count. Copies of one state member count when they replace that member. Callers capturing the original expression keep its text.

## [01]-[REPORTS]

```csharp
static Seq<int> Doubled(Seq<int> values) => values.Fold(Seq<int>(), static (held, value) => [.. held, value * 2]);
static int[] Copied(int[] values) => values.Aggregate(Array.Empty<int>(), static (held, value) => held.Append(value).ToArray());
static int[] Looped(int[] values) {
    int[] held = [];
    foreach (int value in values) held = [.. held, value];
    return held;
}
```

## [02]-[KEEPS]

```csharp
static Seq<int> Joined(Seq<int> head, int tail) => [.. head, tail];
static int[] Doubled(int[] values) => [.. values.Select(static value => value * 2)];
```
