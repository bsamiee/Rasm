# [TRZ3027]

Parity test wrong for negative odd numbers, compare with zero.

The rule evaluates the test for all three possible remainders. A named constant of two or minus two works as a divisor. A property named Count alone gives no guarantee of a nonnegative value.

## [01]-[REPORTS]

```csharp
internal static class Grid {
    internal static bool Odd(int row) => row % 2 == 1;
    internal static bool Even(long row) => row % 2 != 1;
}
```

## [02]-[KEEPS]

```csharp
internal static class Grid {
    internal static bool Odd(int row) => row % 2 != 0;
    internal static bool Unsigned(uint row) => row % 2u == 1u;
}
```
