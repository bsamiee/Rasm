# [TRZS1034]

Suppresses `CA1034` on cases nested inside their union or closed hierarchy.

A nested case can implement a closed interface or inherit a closed base class. Merely nesting another type does not make it a case.

## [01]-[SUPPRESSES]

```csharp
public abstract record Shape {
    internal abstract double Area { get; }

    public sealed record Circle(double Radius) : Shape {
        internal override double Area => Radius * Radius;
    }
}
```

## [02]-[KEEPS]

```csharp
public abstract record Shape {
    public sealed class Palette;
}
```
