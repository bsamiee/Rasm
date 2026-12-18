# [TRZ3047]

Nesting level past the limit, rebuild the nested steps as one chain.

Members nest at most 3 levels deep, or as deep as `taraz_nesting_depth` in `.editorconfig` states for their file.

Diagnostics show the nested construct's first line up to its opening brace, across source line endings.

## [01]-[REPORTS]

```csharp
internal static int Count(int[][] rows) {
    int total = 0;
    foreach (int[] row in rows)
        foreach (int cell in row)
            if (cell > 0) {
                foreach (int other in row)
                    if (other > cell) total += 1;

                total += cell % 2 == 0 ? 2 : 1;
            }

    return total;
}
```

## [02]-[KEEPS]

```csharp
internal static int Count(int[][] rows)
    => rows.SelectMany(static row => row).Sum(static cell => cell switch { > 0 when cell % 2 == 0 => 2, > 0 => 1, _ => 0 });

internal static string Kind(int cell) => cell > 9 ? "large" : cell > 0 ? "small" : "none";
```
