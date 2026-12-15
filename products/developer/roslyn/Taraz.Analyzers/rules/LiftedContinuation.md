# [TRZ1011]

`IO.lift` thunk, `IO.pure` value, or `Pure` value in a continuation lifts what the continuation already evaluates, so write `Map`, query `let`, or the lifted result itself.

## [01]-[REPORTS]

```csharp
internal static IO<int> Doubled(IO<int> source) => source.Bind(static value => IO.lift(() => value * 2));
```

## [02]-[KEEPS]

```csharp
internal static IO<int> Measured(IO<string> source) => source.Bind(static text => IO.lift(() => Measure(text)));
```
