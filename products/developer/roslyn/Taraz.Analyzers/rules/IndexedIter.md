# [TRZ1026]

`Iter` with an index over a foldable passes index 0 for every element, so iterate through `ToIterable()`, which counts them.

The indexed `Foldable.iter` overload delegates to the same trait operation as `Prelude.iter`. Iterating through `ToIterable` supplies the advancing index.

## [01]-[REPORTS]

```csharp
internal static Unit Logged<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> =>
    items.Iter((index, item) => log(item, index));
internal static Unit Each<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> =>
    Foldable.iter((index, item) => log(item, index), items);
```

## [02]-[KEEPS]

```csharp
internal static Unit Logged<F>(K<F, int> items, Action<int, int> log) where F : Foldable<F> =>
    items.ToIterable().Iter(log);
```
