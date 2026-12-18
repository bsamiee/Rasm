# [TRZ3001]

Private member with one reader, fold it into the reader.

`const` and `static readonly` fields initialized by a literal or a computation of literals keep their name, as names state what literals do not. Folds write reader receivers for `this`, read type arguments for type parameters, and lambdas for method groups.

User-defined conversions can run code even on constant input. Fixes keep the conversion's evaluation restrictions.

Members stay when their fold puts a lambda or query inside a lambda argument of an overloaded generic call, as compilers bind an outer lambda once per candidate overload and enclosing binding, then refuse the result (CS9236). Method groups read there become lambdas and stay. Analysis of bound calls and their overloads in scope covers `MapM`, `Traverse`, `Bind`, `Map`, `SelectMany`, and every query clause without a name list.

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
