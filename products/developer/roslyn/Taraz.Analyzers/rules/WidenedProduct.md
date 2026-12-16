# [TRZ3039]

Integer result widened after it overflowed, widen an operand.

A 32-bit shift uses the low five bits of the count. Shifting a byte promoted to int by 32 places leaves the original value intact.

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
static long Unchanged(byte value) => value << 32;
```
