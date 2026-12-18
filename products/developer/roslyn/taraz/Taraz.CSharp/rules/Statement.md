# [TRZ3119]

Imperative statement, write the expression form.

Ordinary methods can delegate a host call or buffer write to a method in another file. Analysis follows fixed dispatch across the compilation and tracks which parameter receives each write. Branches calling a `void` delegate or a method returning `Unit` have no expression form and stay.

Loops over `foreach` stay in any method when each step passes the item to a call that returns nothing and ends in another assembly, a `void` delegate included. Loops adding each item to a collection report, as a query builds it. A `for` or `while` loop whose body only yields its state is an unfold, the form a library's `Generate` or `unfold` holds, and stays. Locals written inside a `ForEach`, `Iter` or `Do` callback belong to TRZ3104.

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

internal static int Printed(string[] lines, TextWriter writer) {
    foreach (string line in lines)
        writer.WriteLine(line);
    return lines.Length;
}
```
