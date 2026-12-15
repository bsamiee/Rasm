# [TRZ3126]

Loop storing one value in each element, call `Fill`.

## [01]-[REPORTS]

```csharp
for (int index = 0; index < cells.Length; index++) cells[index] = value;
```

## [02]-[KEEPS]

```csharp
for (int index = 0; index < cells.Length; index++) cells[index] = index;
```
