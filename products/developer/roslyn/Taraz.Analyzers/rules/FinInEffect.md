# [TRZ1019]

Result type inside an effect carries a second failure channel, so return the effect alone and fail through it.

A partial definition and its implementation share a signature. The declaration owns the finding for each result or parameter.

## [01]-[REPORTS]

```csharp
internal static IO<Fin<int>> Load(Fin<int> value) => IO.pure(value);
```

## [02]-[KEEPS]

```csharp
internal static IO<Option<int>> Find(Option<int> value) => IO.pure(value);
```
