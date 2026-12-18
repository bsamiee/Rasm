# [TRZ1008]

`Match` passing one case through, call the one-handler member.

Roslyn compares both the fallback parameter and the result with their full nullable annotations. Quoted calls keep their original shape.

## [01]-[REPORTS]

```csharp
internal static string Named(Option<string> value) => value.Match(Some: static held => held, None: static () => "fallback");
```

## [02]-[KEEPS]

```csharp
internal static string Trimmed(Option<string> value) => value.Match(Some: static held => held.Trim(), None: static () => "fallback");
```
