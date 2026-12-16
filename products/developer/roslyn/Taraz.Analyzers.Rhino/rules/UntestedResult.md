# [TRZ2034]

Test documented failure results before dereferencing or indexing them. RhinoCommon can return null from a geometry operation or an empty array from `Curve.JoinCurves`. Grasshopper 2 spatial searches can return `-1`. A mesh collapse failure returns a negative count, which cannot size an array or index a collection. Local copies carry these contracts to their uses.

For annotated nullable results, the C# compiler owns the diagnostic when nullable warnings are enabled. Unannotated members retain their documented contracts.

## [01]-[REPORTS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance).Length;
```

## [02]-[KEEPS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance)?.Length ?? 0;
```
