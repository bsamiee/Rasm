# [TRZ1018]

Error message holds an unfilled placeholder, interpolate the value.

Roslyn recognizes identifiers in placeholders, and a concatenation of literals reads as one literal. Derived constructors must pass the literal through to the error message. Doubled braces, positional items and unrelated string arguments stay intact.

## [01]-[REPORTS]

```csharp
internal static Error Missing(string key) => Error.New("{key} is missing");
internal static Error Joined(string key) => Error.New("{key}" + " is missing");
```

## [02]-[KEEPS]

```csharp
internal static Error Missing(string key) => Error.New($"{key} is missing");
Error literal = Error.New("{{key}} is a placeholder");
```
