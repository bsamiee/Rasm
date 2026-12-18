# [TRZ2034]

Test documented failure results before using them. RhinoCommon can return null from a geometry operation or a property (`ViewTable.ActiveView`), or an empty array from `Curve.JoinCurves`. Grasshopper 2 spatial searches can return `-1`. A mesh collapse failure returns a negative count, which cannot size an array or index a collection. Local copies keep these contracts. Passing a null result to a parameter annotated as never null is a use.

For annotated nullable results, the C# compiler owns the diagnostic when nullable warnings are enabled. Unannotated members retain their documented contracts.

## [01]-[REPORTS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance).Length;

static void Redraw(RhinoDoc doc) => doc.Views.ActiveView.Redraw();
```

## [02]-[KEEPS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance)?.Length ?? 0;

static void Redraw(RhinoDoc doc) => doc.Views.ActiveView?.Redraw();
```
