# [TRZ3039]

Integer result widened after it overflowed, widen an operand.

## [01]-[REPORTS]

```csharp
internal static class Sizes {
    internal static long Area(int width, int height) => (long)(width * height);
    internal static ulong Mask(int bit) => (ulong)(1 << bit);
}
```

## [02]-[KEEPS]

```csharp
internal static class Sizes {
    internal static long Area(int width, int height) => (long)width * height;
    internal static long Seconds(int hours) => hours * 3_600;
}
```
