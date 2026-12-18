# [TRZ1023]

Unwrap that throws a failure its function can return turns an expected failure into an exception, so return or bind the carrier.

Guards establish success through outcome properties or case types. Throwing callbacks alone cannot establish that unrelated methods discard failures.

## [01]-[REPORTS]

```csharp
internal static IO<int> Parsed(Fin<int> parsed) => IO.lift(() => parsed.ThrowIfFail());
```

## [02]-[KEEPS]

```csharp
internal static int Checked(Fin<int> parsed) => parsed.IsSucc ? parsed.ThrowIfFail() : 0;
internal static Fin<int> Cased(Fin<int> parsed) => parsed is Fin<int>.Succ ? parsed.ThrowIfFail() + 1 : parsed;
```
