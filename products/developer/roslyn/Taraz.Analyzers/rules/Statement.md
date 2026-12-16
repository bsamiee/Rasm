# [TRZ3119]

Imperative statement, write the expression form.

An ordinary method can delegate a host call or a buffer write to a method in another file. The analysis follows fixed dispatch across the compilation and tracks which parameter receives the write.

## [01]-[REPORTS]

```csharp
internal sealed class Summed : Component {
    protected override void Process(IDataAccess access) {
        double total = 0;
        foreach (double value in new[] { 1d, 2d })
            total += value;
        _ = total;
    }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Markers(Point3d[] points) : DisplayConduit {
    protected override void DrawForeground(DrawEventArgs e) {
        foreach (Point3d point in points)
            e.Display.DrawPoint(point);
    }
}
```
