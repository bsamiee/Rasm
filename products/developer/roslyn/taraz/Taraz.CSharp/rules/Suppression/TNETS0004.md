# [TNETS0004]

Suppresses `CA1034` on cases nested inside their union or closed hierarchy.

Roslyn supplies native union cases through `UnionCaseTypes`. Nested hierarchy cases inherit the enclosing closed base or implement the enclosing closed interface.

## [01]-[SUPPRESSES]

```csharp
public readonly union Outline(Outline.Point, Outline.Circle) {
    public sealed record Point(double X, double Y);
    public sealed record Circle(double Radius);
}
```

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
