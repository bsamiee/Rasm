# [TRZ1025]

`Finally` over an evaluated failure (`IO.fail` or a lift of a failed `Fin` or `Either`) returns the failure without running cleanup, so register the cleanup with `use` in the owning `Bracket`.

## [01]-[REPORTS]

```csharp
internal static IO<int> Stopped(Error failure, IO<Unit> close) => IO.fail<int>(failure).Map(static value => value * 2).Finally(close);
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Read(IO<int> read, IO<Unit> close) => IO.liftVAsync(env => read.RunAsync(env)).Finally(close);
```
