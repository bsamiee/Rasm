# [TRZ2304]

Geometry read from a Grasshopper input can belong to an upstream component. Editing that geometry in place also changes the value seen by other readers. The diagnostic follows input values through aliases and the collection members that expose the original items. It covers mutating method calls and property writes on the geometry, its component lists, and elements those lists edit in place.

`Deform.ToMorph` returns the morph its deform caches. Call `CreateMorph` before changing `Tolerance`, `QuickPreview`, or `PreserveStructure`.

## [01]-[REPORTS]

```csharp
access.GetItem(0, out Curve curve);
curve.Translate(1.0, 0.0, 0.0);
```

```csharp
access.GetItem(0, out Mesh mesh);
mesh.Vertices.SetVertex(0, Point3d.Origin);
```

## [02]-[KEEPS]

```csharp
access.GetItem(0, out Curve curve);
Curve moved = curve.DuplicateCurve();
moved.Translate(1.0, 0.0, 0.0);
```

```csharp
Curve[] items = curves.ToItemArray(ToArrayMethod.Always);
items[0] = items[0].DuplicateCurve();
items[0].Translate(1.0, 0.0, 0.0);
```
