# [TRZ3126]

Loop storing one value in each element, call `Fill`.

A loop starting at Length minus one and ending at zero covers the same elements. The assigned value must stay independent of the index.

## [01]-[REPORTS]

```csharp
for (int index = 0; index < cells.Length; index++) cells[index] = value;
for (int index = cells.Length - 1; index >= 0; index--) cells[index] = value;
```

## [02]-[KEEPS]

```csharp
for (int index = 0; index < cells.Length; index++) cells[index] = index;
```
