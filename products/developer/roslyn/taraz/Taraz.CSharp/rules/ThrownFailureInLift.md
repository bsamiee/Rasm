# [TRZ1023]

Unwrap that throws a failure its function can return turns an expected failure into an exception, so return or bind the carrier.

Throwing callbacks alone cannot establish that unrelated methods discard failures. Analysis recognizes failure handlers on the carrier and direct unwrap methods.

## [01]-[REPORTS]

```csharp
internal static IO<int> Parsed(Fin<int> parsed) => IO.lift(() => parsed.ThrowIfFail());
```

## [02]-[KEEPS]

```csharp
internal static int Checked(Fin<int> parsed) => parsed.IsSucc ? parsed.ThrowIfFail() : 0;
```
