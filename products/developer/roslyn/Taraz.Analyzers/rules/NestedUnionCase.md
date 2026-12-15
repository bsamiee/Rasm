# [TRZS1034]

Suppresses `CA1034` on cases nested inside their union or closed hierarchy.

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
