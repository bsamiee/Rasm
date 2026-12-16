# [TRZ1013]

`Catch` with a predicate over an evaluated failure skips the predicate, so recover through `| @catch(predicate, handler)`.

The rewrite retains the evaluation order of named arguments and uses the parameter names on the selected recovery method. Quoted calls remain intact.

## [01]-[REPORTS]

```csharp
internal static IO<int> Failed(Error failure) => IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Deferred() => IO.lift(static () => 1).Catch(static _ => false, static _ => IO.pure(0));
```
