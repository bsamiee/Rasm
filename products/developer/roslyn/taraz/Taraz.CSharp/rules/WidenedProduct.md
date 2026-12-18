# [TRZ3039]

Integer result widened after it overflowed, widen an operand.

Constant factors are judged by the range they leave, and 32-bit shifts use the count's low five bits. `double` and `decimal` targets report a product of variables alone.

## [01]-[REPORTS]

```csharp
internal static class Sizes {
    internal static long Area(int width, int height) => (long)(width * height);
    internal static ulong Mask(int bit) => (ulong)(1 << bit);
    internal static long Seconds(int hours) => hours * 3_600;
    internal static double Weighted(int sum, int weight) => sum * weight;
}
```

## [02]-[KEEPS]

```csharp
internal static class Sizes {
    internal static long Area(int width, int height) => (long)width * height;
    internal static long Seconds(short hours) => hours * 3_600;
}
static long Unchanged(byte value) => value << 32;
```
