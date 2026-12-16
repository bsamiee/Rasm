# [TRZ2311]

Loop in `Process` with no read of the solution token, test it.

## [01]-[REPORTS]

```csharp
protected override void Process(IDataAccess access) {
    _ = access.GetItem(0, out int count);
    for (int index = 0; index < count; index++) Step(index);
}
```

## [02]-[KEEPS]

```csharp
protected override void Process(IDataAccess access) {
    _ = access.GetItem(0, out int count);
    for (int index = 0; index < count && !access.Solution.Token.IsCancellationRequested; index++) Step(index);
}
```
