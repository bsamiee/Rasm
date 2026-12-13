# [TRZ1025]

`IO.fail` and direct lifts of rejected `Fin` or `Either` values create evaluated failures whose `Finally` returns the same failure. `Map` and `Bind` can forward that failure to a later finalizer.

## [01]-[REFUSES]

```csharp
token.IsCancellationRequested
    ? IO.fail<int>(Errors.Cancelled).Finally(IO.lift(owned.Dispose))
    : IO.liftVAsync(() => read.RunAsync(token)).Finally(IO.lift(owned.Dispose));
```

## [02]-[ACCEPTS]

```csharp
IO.liftVAsync(() => read.RunAsync(token)).Finally(IO.lift(owned.Dispose));
```

Use `use` inside `Bracket` to tie cleanup to successful acquisition.
