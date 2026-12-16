# [TRZ1027]

`Seq.TraverseM` under `IO` wraps every earlier step again for each element, so traverse once with an ordered loop sharing the `EnvIO`.

The result must be a computation under `IO`. An `IO` type appearing elsewhere in the generic arguments does not determine how the traversal runs.

## [01]-[REPORTS]

```csharp
internal static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.TraverseM(size).As();
```

## [02]-[KEEPS]

```csharp
internal static IO<Seq<int>> Sizes(Seq<string> names, Func<string, IO<int>> size) => names.Traverse(size).As();
```
