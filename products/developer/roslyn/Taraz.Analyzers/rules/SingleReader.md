# [TRZ3001]

Private member with one reader, fold it into the reader.

## [01]-[REPORTS]

```csharp
internal sealed class Panel {
    private const int Gap = 8;

    private static int Scaled(int size, int factor) => size * factor;

    internal static int Width(int size) => Scaled(size, 2) + Gap;
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Panel {
    private static long Wide(int size) => size;

    internal static long Width(int size) => Wide(size) * 2;
}

internal static unsafe class Addresses {
    private static int Read(int source, int offset) => *&source + offset;

    internal static Func<int, int> Offsets(int source) => offset => Read(source, offset);
}
```
