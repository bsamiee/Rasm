# [TRZ1026]

`Iter` with an index over a foldable passes index 0 for every element, so iterate through `ToIterable()`, which counts them.

## [01]-[REPORTS]

```csharp
internal static Unit Logged<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> =>
    items.Iter((index, item) => log(item, index));
```

## [02]-[KEEPS]

```csharp
internal static Unit Logged<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> =>
    items.ToIterable().Iter(log);
```
