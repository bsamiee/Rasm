# [TRZ3001]

Private member with one reader, fold it into the reader.

A `const` or `static readonly` field initialized by a literal or a computation of literals keeps its name, as the name states what its literal does not. A fold writes the reader's receiver for `this`, the read's type arguments for its type parameters, and a lambda for a method group.

## [01]-[REPORTS]

```csharp
internal sealed class Panel {
    private static int Scaled(int size, int factor) => size * factor;

    private static string Described<T>() => typeof(T).Name;

    internal static int Width(int size) => Scaled(size, 2);

    internal static string Named() => Described<int>();
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Panel {
    private const int Gap = 8;

    private static long Wide(int size) => size;

    internal static int Spaced(int size) => size + Gap;

    internal static long Width(int size) => Wide(size) * 2;
}

internal static unsafe class Addresses {
    private static int Read(int source, int offset) => *&source + offset;

    internal static Func<int, int> Offsets(int source) => offset => Read(source, offset);
}
```
