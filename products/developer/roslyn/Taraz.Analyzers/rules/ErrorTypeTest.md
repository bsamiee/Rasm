# [TRZ1003]

Type test on `Error`, call `IsType` or `Filter`.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error is Rejected.Missing<string>;
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();
```
