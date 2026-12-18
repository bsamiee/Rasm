# [TRZ3136]

Divisor kept above zero by a value so small that the quotient is infinite, handle zero as its own case.

Analysis divides a constant dividend by the smallest value the divisor can take. Variable dividends can be zero beside a zero divisor and are left alone.

## [01]-[REPORTS]

```csharp
internal static double Rate(double seconds) => 1d / Math.Max(seconds, double.Epsilon);
```

## [02]-[KEEPS]

```csharp
internal static double? Rate(double seconds) => seconds > 1e-9 ? 1d / seconds : null;
internal static double Unit(double part, double length) => part / Math.Max(length, double.Epsilon);
```
