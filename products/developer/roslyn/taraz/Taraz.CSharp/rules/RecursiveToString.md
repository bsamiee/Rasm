# [TRZ3140]

Property printed by a generated `ToString` returns a record that prints it again, declare a method.

Generated text includes every public property with a getter. Records with a handwritten `ToString` or `PrintMembers`, nullable results, and open base records are left alone.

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
