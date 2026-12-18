# [TRZ1030]

Recovery from expected errors replaces a cancellation, exclude `Errors.Cancelled`.

`Errors.Cancelled` is an `Expected` error, so `IsExpected` and `IsType<Expected>()` accept it, and a handler returning a value lets a canceled effect continue.

Handlers that fail again, test the error themselves, or return a call of the same project that receives it stay. Recovery from every error stays, as its author accepts cancellation too.

## [01]-[REPORTS]

```csharp
internal static IO<int> Counted(IO<int> source) => source | @catch(static error => error.IsExpected, static _ => IO.pure(0));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Counted(IO<int> source)
    => source | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(0));
```
