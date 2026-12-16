# [TRZ1003]

Type test on `Error`, call `IsType` or `Filter`.

The name of a member in a `nameof` expression describes the program. It tells the caller nothing about the type of a runtime failure.

A `GetType()` whose result only becomes text (`ToString`, `Name`, `FullName`, interpolation, or concatenation) tests nothing, so it stays. A pattern that pins `Count` to 1 beside a typed `Head` asks for exactly one error, so it stays too. The rule decides both from the bound `Object.ToString`, `MemberInfo.Name`, `Type.FullName`, `Error.Count`, and `Error.Head` members.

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
