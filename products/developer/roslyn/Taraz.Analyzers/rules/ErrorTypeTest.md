# [TRZ1003]

Type test on `Error`, call `IsType` or `Filter`.

The name of a member in a `nameof` expression describes the program. It tells the caller nothing about the type of a runtime failure.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error is Rejected.Missing<string>;
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();
```
