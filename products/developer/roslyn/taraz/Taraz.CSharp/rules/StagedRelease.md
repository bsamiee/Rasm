# [TRZ1035]

Effects that return another effect cannot guarantee anyone runs it, so register a release in the effect that creates its resource.

Resources must come from a constructor the outer effect lifts, with `use` or `useAsync` in the returned effect.

## [01]-[REPORTS]

```csharp
static IO<IO<long>> Planned(string path) =>
    from stream in IO.lift(() => new FileStream(path, FileMode.Open))
    select use(IO.pure(stream)).Map(static held => held.Length).Bracket();
```

## [02]-[KEEPS]

```csharp
static IO<IO<long>> Planned(string path) => IO.pure(use(() => new FileStream(path, FileMode.Open)).Map(static held => held.Length).Bracket());
```
