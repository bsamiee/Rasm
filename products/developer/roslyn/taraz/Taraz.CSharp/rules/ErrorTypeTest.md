# [TRZ1003]

Type test on `Error`, call `IsType` or `Filter`.

Member names in a `nameof` expression describe the program and tell callers nothing about a runtime failure's type.

`GetType()` calls with a result that only becomes text (`ToString`, `Name`, `FullName`, interpolation, or concatenation) test nothing and stay. Patterns pinning `Count` to 1 beside a typed `Head` ask for exactly one error and stay. Analysis decides both from bound `Object.ToString`, `MemberInfo.Name`, `Type.FullName`, `Error.Count`, and `Error.Head` members.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error is Rejected.Missing<string>;
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();

internal static string Tag(Error error) => error.GetType().ToString();

internal static Option<Expected> Sole(Error error) => error is { Count: 1, Head: Expected expected } ? Some(expected) : None;
```
