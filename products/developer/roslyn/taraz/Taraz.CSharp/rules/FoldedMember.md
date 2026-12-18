# [TRZ3015]

Member with one reader in its assembly, fold it into the reader.

`const` and `static readonly` fields initialized by a literal or a computation of literals keep their name, and method groups fold as lambdas.

User conversions can execute code. Analysis distinguishes them from built-in conversions and reads each element of a constant membership test once.

Internal members stay when their assembly grants internals to a friend, unless MSBuild property `TestAssemblyName` names that friend.

Members stay when their fold puts a lambda or query, query clauses included, inside a lambda argument of an overloaded generic call, as compilers bind an outer lambda once per candidate overload and enclosing binding, then refuse the result (CS9236). Analysis reads the bound call and its overloads in scope, never a name list.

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
