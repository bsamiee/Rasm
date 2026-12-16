# [TRZ2311]

A loop reached during a solve needs to observe the solution token if its iteration count can depend on the input or on changing state. A token read elsewhere in the component says nothing about that loop. Check cancellation in the loop or in a helper it calls.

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
