# [TRZ3001]

Private member with one reader, fold it into the reader.

A `const` or `static readonly` field initialized by a literal or a computation of literals keeps its name, as the name states what its literal does not. A fold writes the reader's receiver for `this`, the read's type arguments for its type parameters, and a lambda for a method group.

A user-defined conversion can run code even when its input is a constant. The fix keeps the evaluation restrictions for that operation.

A member stays when its fold would put a lambda or a query inside the lambda of an overloaded generic call, as the compiler binds that lambda once per candidate overload and enclosing binding, then refuses the result (CS9236). A method group read there becomes a lambda, so it stays too. The rule reads the bound call and its overloads in scope, so `MapM`, `Traverse`, `Bind`, `Map`, `SelectMany`, and every query clause qualify without a list of names.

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

internal static class Totals {
    private static int Total(int[] values) => values.Sum(cell => cell * 2);

    internal static IEnumerable<int> Each(IEnumerable<int[]> rows) => rows.Select(row => Total(row));
}

internal static unsafe class Addresses {
    private static int Read(int source, int offset) => *&source + offset;

    internal static Func<int, int> Offsets(int source) => offset => Read(source, offset);
}
```
