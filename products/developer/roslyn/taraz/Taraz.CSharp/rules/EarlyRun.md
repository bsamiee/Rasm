# [TRZ1028]

`Run` without an environment inside an effect lambda starts a new environment, so bind the inner effect or pass the lambda's own `EnvIO`.

Runs inside `Match`, `Map`, or `Bind` of a result belong to the effect around it. Null, default, and an `EnvIO.New` call without a caller token or resources supply no environment.

## [01]-[REPORTS]

```csharp
internal static IO<int> Summed(IO<int> source, IO<int> other) => source.Bind(value => IO.pure(value + other.Run()));
static IO<int> Missing(IO<int> other) => IO.lift(() => other.Run(default(EnvIO)));
static IO<int> Matched(Fin<int> found, IO<int> other) => IO.lift(() => found.Match(Succ: static value => value, Fail: _ => other.Run()));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Summed(IO<int> source, IO<int> other) =>
    from value in source
    from added in other
    select value + added;
static IO<int> Passed(IO<int> other) => IO.lift(env => other.Run(env));
```
