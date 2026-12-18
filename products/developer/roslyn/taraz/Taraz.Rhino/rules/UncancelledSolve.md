# [TRZ2311]

Loops a solve reaches must observe the solution token when their iteration count can depend on input or changing state. Token reads elsewhere in the component leave the loop unchecked. Check cancellation in the loop or in a helper it calls, on the solution token, a parameter receiving it, or a source linked to it. Loops with constant bounds and a constant step are exempt.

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
