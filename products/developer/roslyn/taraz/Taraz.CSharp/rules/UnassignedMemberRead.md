# [TRZ3139]

Constructor uses its own member before assigning what that member reads.

Getters and methods report when they dereference a read-only reference member on every path. Member initializers run before constructor bodies and count as assignments.

## [01]-[REPORTS]

```csharp
internal sealed class Wall {
    internal Wall(IReadOnlyList<double> courses) {
        Half = Count / 2;
        Courses = courses;
    }

    internal IReadOnlyList<double> Courses { get; }
    internal int Half { get; }
    internal int Count => Courses.Count;
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Wall {
    internal Wall(IReadOnlyList<double> courses) {
        Courses = courses;
        Half = Count / 2;
    }

    internal IReadOnlyList<double> Courses { get; }
    internal int Half { get; }
    internal int Count => Courses.Count;
}
```
