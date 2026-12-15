# [TRZ1013]

`Catch` with a predicate over an evaluated failure skips the predicate, so recover through `| @catch(predicate, handler)`.

## [01]-[REPORTS]

```csharp
internal static IO<int> Failed(Error failure) => IO.fail<int>(failure).Catch(static _ => false, static _ => IO.pure(0));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Deferred() => IO.lift(static () => 1).Catch(static _ => false, static _ => IO.pure(0));
```
