# [TRZ3117]

Trailing comma out of place, end a list closing below its last element with one and a single-line list without.

## [01]-[REPORTS]

```csharp
internal static class Items {
    internal static int[] Single => [1, 2,];

    internal static int[] Split => [
        1,
        2
    ];
}
```

## [02]-[KEEPS]

```csharp
internal static class Items {
    internal static int[] Single => [1, 2];

    internal static int[] Split => [
        1,
        2,
    ];

    internal static int[] Closed => [
        1,
        2];
}
```
