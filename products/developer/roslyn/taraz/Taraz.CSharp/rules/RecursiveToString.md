# [TRZ3140]

A generated `ToString` follows a property back to the same record and overflows the stack.

Record formatting reads public instance properties. The rule follows the records those properties return and stops at a custom `ToString` or `PrintMembers`. It reports a cycle only when the return values and their formatting are known.

## [01]-[REPORTS]

```csharp
public sealed record Direction(double X, double Y) {
    public Direction Reversed => new(-X, -Y);
}
```

## [02]-[KEEPS]

```csharp
public sealed record Direction(double X, double Y) {
    public double Length => double.Hypot(X, Y);

    public Direction Reversed() => new(-X, -Y);
}
```
