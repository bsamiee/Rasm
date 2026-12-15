# [TRZ1001]

Explicit result lift, write the value.

## [01]-[REPORTS]

```csharp
internal static Fin<int> Parsed(string text) => Fin.Succ(text.Length);
```

## [02]-[KEEPS]

```csharp
internal static Fin<Error> Held() => Fin.Succ(Error.New("held"));
```
