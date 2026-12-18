# [TRZ1036]

`IO.lift` accepts an `Action` and yields `Unit`, so pass the action without `fun`.

Functions returning a value keep their own overload.

## [01]-[REPORTS]

```csharp
static IO<Unit> Cleared(Action clear) => IO.lift(fun(clear));
```

## [02]-[KEEPS]

```csharp
static IO<Unit> Cleared(Action clear) => IO.lift(clear);
static Func<Unit> Deferred(Action clear) => fun(clear);
```
