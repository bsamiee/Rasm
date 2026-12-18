# [TRZ3118]

Value derived from changing state stored, derive it at each use.

Copies, views, and values computed from a held collection report when another member changes that collection. Views over an array show element writes and report when the array is replaced. Immutable sources are left alone.

## [01]-[REPORTS]

```csharp
internal sealed class Track {
    private readonly List<double> _points;
    private readonly double[] _snapshot;
    private readonly int _count;

    internal Track(List<double> points) {
        _points = points;
        _snapshot = _points.ToArray();
        _count = _points.Count;
    }

    internal void Append(double point) => _points.Add(point);

    internal double Last => _snapshot[_count - 1];
}
```

## [02]-[KEEPS]

```csharp
public sealed class Track(IEnumerable<double> points) {
    private readonly double[] _points = points.ToArray();
}

public sealed class Lookup(ImmutableArray<string> names) {
    private readonly FrozenSet<string> _known = names.ToFrozenSet();

    public bool Holds(string name) => _known.Contains(name) && names.Length > 0;
}
```
