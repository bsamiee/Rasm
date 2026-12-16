# [TRZ3037]

Repeated method implementation.

Each copy points to the earliest matching declaration in source order. The comparison includes static and readonly modifiers, parameter types and return nullability.

## [01]-[REPORTS]

```csharp
internal sealed class Prices {
    private static decimal Gross(decimal net, decimal rate) => decimal.Round(net * (1m + rate), 2);

    private static decimal Total(decimal amount, decimal tax) => decimal.Round(amount * (1m + tax), 2);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Prices {
    private static decimal Gross(decimal net, decimal rate) => decimal.Round(net * (1m + rate), 2);

    private static decimal Floor(decimal amount, decimal tax) => decimal.Floor(amount * (1m + tax));
}
```
