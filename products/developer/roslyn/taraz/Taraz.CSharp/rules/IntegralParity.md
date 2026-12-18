# [TRZ3027]

Parity test wrong for negative odd numbers, compare with zero.

Analysis evaluates the test for every possible remainder. Divisors can be named constants of 2 or -2, and a local can hold the remainder. Lengths, counts, absolute values, element indexes and unsigned values are nonnegative, and so is a `Math.Max` with a nonnegative argument. A `Count` or `Length` declared in source counts when its type is enumerable or has an `int` indexer, as a plain property of that name can hold any number.

## [01]-[REPORTS]

```csharp
internal static class Grid {
    internal static bool Odd(int row) => row % 2 == 1;
    internal static bool Even(long row) => row % 2 != 1;
    internal static bool Wide(Int128 row) => row % 2 == 1;
}
```

## [02]-[KEEPS]

```csharp
internal static class Grid {
    internal static bool Odd(int row) => row % 2 != 0;
    internal static bool Unsigned(uint row) => row % 2u == 1u;
    internal static bool Counted(int[] rows) => rows.Length % 2 == 1;
}
```
