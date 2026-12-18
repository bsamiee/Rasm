# [TRZ1028]

`Run` without an environment inside a lambda an effect member takes runs the inner effect under a new environment, so bind it or pass the lambda's own `EnvIO`.

Passing null or default to a runner still leaves the inner effect without the enclosing environment.

## [01]-[REPORTS]

```csharp
internal static IO<int> Summed(IO<int> source, IO<int> other) => source.Bind(value => IO.pure(value + other.Run()));
static IO<int> Missing(IO<int> other) => IO.lift(() => other.Run(default(EnvIO)));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Summed(IO<int> source, IO<int> other) =>
    from value in source
    from added in other
    select value + added;
```
