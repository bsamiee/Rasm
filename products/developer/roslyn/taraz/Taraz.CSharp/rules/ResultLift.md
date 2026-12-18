# [TRZ1001]

Explicit result lift, write the value.

Incomplete candidates or missing speculative bindings leave the explicit lift in place. Conversions and surrounding overloads must survive removal together.

## [01]-[REPORTS]

```csharp
internal static Fin<int> Parsed(string text) => Fin.Succ(text.Length);
```

## [02]-[KEEPS]

```csharp
internal static Fin<Error> Held() => Fin.Succ(Error.New("held"));
```
