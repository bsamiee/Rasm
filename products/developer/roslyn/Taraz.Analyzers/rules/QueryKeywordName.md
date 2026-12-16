# [TRZ3049]

Query keyword named as a value read inside a query, rename it.

## [01]-[REPORTS]

```csharp
static int[] Shifted(int[] values, int @on) => [.. from value in values select value + @on];
```

## [02]-[KEEPS]

```csharp
static int[] Shifted(int[] values, int offset) => [.. from value in values select value + offset];
static int Plain(int @on) => @on + 1;
```
