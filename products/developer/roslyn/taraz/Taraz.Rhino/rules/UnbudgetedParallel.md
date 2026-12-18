# [TRZ2305]

Grasshopper already solves components in parallel. `Parallel` loops, their `ForAsync` and `ForEachAsync` forms, and executed `AsParallel` queries reached from `Process` take pool threads outside the solver budget. Call `ParallelBudget.For` to share it.

## [01]-[REPORTS]

```csharp
protected override void Process(IDataAccess access) => Parallel.For(0, count, step);
```

## [02]-[KEEPS]

```csharp
protected override void Process(IDataAccess access) => ParallelBudget.For(0, count, token, step);
```
