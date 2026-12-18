# [TRZ1003]

Type or code test on `Error`, search every accumulated error.

`ManyErrors` holds accumulated failures under its own type and code, and `Head` returns only the first of them. `IsType` and `Is` search every level, and `FoldM` and `ForAllM` visit each error.

`GetType()` calls with a result that only becomes text (`ToString`, `Name`, `FullName`, interpolation, or concatenation) test nothing. Values with a `Count` below 2, values tested against `ManyErrors`, and errors built from a message or code hold one error.

## [01]-[REPORTS]

```csharp
internal static bool Missing(Error error) => error is Rejected.Missing<string>;
internal static bool First(Error error) => error.Head is Expected;
internal static bool Late(Error error) => error.Code == ErrorCodes.TimedOut;
```

## [02]-[KEEPS]

```csharp
internal static bool Missing(Error error) => error.IsType<Rejected.Missing<string>>();

internal static bool Late(Error error) => error.Is(Errors.TimedOut);

internal static string Tag(Error error) => error.GetType().ToString();

internal static Option<Expected> Sole(Error error) => error is { Count: 1, Head: Expected expected } ? Some(expected) : None;
```
