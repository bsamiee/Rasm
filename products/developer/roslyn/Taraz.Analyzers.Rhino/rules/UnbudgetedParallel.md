# [TRZ2305]

`Parallel` loop inside `Process`, call `ParallelBudget`.

## [01]-[REPORTS]

```csharp
protected override void Process(IDataAccess access) => Parallel.For(0, count, step);
```

## [02]-[KEEPS]

```csharp
protected override void Process(IDataAccess access) => ParallelBudget.For(0, count, token, step);
```
