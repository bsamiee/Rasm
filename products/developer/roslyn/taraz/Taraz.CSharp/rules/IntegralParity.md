# [TRZ3027]

Parity test wrong for negative odd numbers, compare with zero.

Analysis evaluates the test for every possible remainder. Named constants of 2 or -2 work as divisors. Properties named `Count` alone guarantee no nonnegative value.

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
