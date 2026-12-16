# [TRZ2304]

Geometry read from a Grasshopper input can belong to an upstream component. Editing that geometry in place also changes the value seen by other readers. The diagnostic follows input values through aliases and the collection members that expose the original items. It covers mutating method calls and property writes.

## [01]-[REPORTS]

```csharp
access.GetItem(0, out Curve curve);
curve.Translate(1.0, 0.0, 0.0);
```

## [02]-[KEEPS]

```csharp
access.GetItem(0, out Curve curve);
Curve moved = curve.DuplicateCurve();
moved.Translate(1.0, 0.0, 0.0);
```
