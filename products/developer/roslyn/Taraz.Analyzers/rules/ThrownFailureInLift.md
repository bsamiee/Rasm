# [TRZ1023]

Unwrap that throws a failure its function can return turns an expected failure into an exception, so return or bind the carrier.

A throwing callback alone cannot establish that an unrelated method discards a failure. The analysis recognizes failure handlers on the carrier and direct unwrap methods.

## [01]-[REPORTS]

```csharp
internal static IO<int> Parsed(Fin<int> parsed) => IO.lift(() => parsed.ThrowIfFail());
```

## [02]-[KEEPS]

```csharp
internal static int Checked(Fin<int> parsed) => parsed.IsSucc ? parsed.ThrowIfFail() : 0;
```
