# [TRZ1025]

`IO.fail` and direct lifts of rejected `Fin` or `Either` values create evaluated failures whose `Finally` returns the same failure. `Map` and `Bind` can forward that failure to a later finalizer.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `SkippedFinalizer`               |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `SkippedFinalizerRule`           |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

```csharp
token.IsCancellationRequested
    ? IO.fail<int>(Errors.Cancelled).Finally(IO.lift(owned.Dispose))
    : IO.liftVAsync(() => read.RunAsync(token)).Finally(IO.lift(owned.Dispose));
```

## [03]-[ACCEPTS]

```csharp
IO.liftVAsync(() => read.RunAsync(token)).Finally(IO.lift(owned.Dispose));
```

Use `use` inside `Bracket` to tie cleanup to successful acquisition.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`Finally` skips this evaluated failure. Register the cleanup with `use` in the owning `Bracket`, or defer the failing operation before attaching the finalizer.
```
