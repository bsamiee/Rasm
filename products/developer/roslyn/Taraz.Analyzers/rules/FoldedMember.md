# [TRZ3015]

Member with one reader in its assembly, fold it into the reader.

A `const` or `static readonly` field initialized by a literal or a computation of literals keeps its name, and a method group folds as a lambda.

A user conversion can execute code. The rule distinguishes it from a built-in conversion and reads the elements of a constant membership test once.

A member stays when its fold would put a lambda or a query inside the lambda of an overloaded generic call, query clauses included, as the compiler binds that lambda once per candidate overload and enclosing binding, then refuses the result (CS9236). The rule reads the bound call and its overloads in scope, never a list of names.

## [01]-[REPORTS]

```csharp
internal static class Limits {
    internal static int Clamp(int value) => Math.Clamp(value, 0, 9);
}

internal static class Client {
    internal static IEnumerable<int> Attempts(int[] values) => values.Select(Limits.Clamp);
}
```

## [02]-[KEEPS]

```csharp
internal static class Limits {
    internal const int Retries = 3;
}

internal static class Client {
    internal static int Attempts() => Limits.Retries + 1;
}

internal static class Rows {
    internal static int Total(int[] values) => values.Sum(cell => cell * 2);
}

internal static class Report {
    internal static IEnumerable<int> Totals(IEnumerable<int[]> rows) => from row in rows select Rows.Total(row);
}
```
