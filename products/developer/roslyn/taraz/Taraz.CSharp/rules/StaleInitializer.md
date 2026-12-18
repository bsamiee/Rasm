# [TRZ3038]

Derived record member stored at construction, compute it from the members.

Constructor assignments and base constructor arguments report like initializers. Copy constructors that reset a member, with a deferred value for instance, keep it current.

Fixes require a plain getter and a calculation safe to repeat. Setters, accessor attributes, or calls that can run on every read leave the repair to the author.

## [01]-[REPORTS]

```csharp
internal sealed record Job(string Folder, string Stem) {
    internal string Path { get; } = Folder + "/" + Stem;

    internal Job Renamed(string stem) => this with { Stem = stem };
}

public abstract record Shape(ImmutableArray<double> Sides);

public sealed record Square(double Side) : Shape([Side, Side, Side, Side]);
```

## [02]-[KEEPS]

```csharp
internal sealed record Job(string Folder, string Stem) {
    internal string Path => Folder + "/" + Stem;

    internal Guid Id { get; } = Guid.NewGuid();
}
```
