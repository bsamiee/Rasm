# [TRZ1019]

Result type inside an effect adds a second failure channel, so return the effect alone and fail through it.

Partial definitions and their implementations share a signature and one finding. Locals holding a library call's own nested result stay silent when the library takes every read.

## [01]-[REPORTS]

```csharp
internal static IO<Fin<int>> Load(Fin<int> value) => IO.pure(value);
```

## [02]-[KEEPS]

```csharp
internal static IO<Option<int>> Find(Option<int> value) => IO.pure(value);
internal static IO<int> Joined(FinT<IO, int> rows) {
    IO<Fin<int>> attempted = rows.Run().As();
    return attempted.Bind(static found => IO.lift(found));
}
```
