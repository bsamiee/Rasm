# [TRZ1018]

Error message holds an unfilled placeholder, interpolate the value.

## [01]-[REPORTS]

```csharp
internal static Error Missing(string key) => Error.New("{key} is missing");
```

## [02]-[KEEPS]

```csharp
internal static Error Missing(string key) => Error.New($"{key} is missing");
```
