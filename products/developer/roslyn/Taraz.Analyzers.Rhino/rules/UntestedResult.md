# [TRZ2034]

Result documented as failure used with no test, test it first.

A member RhinoCommon annotates as returning a non-null reference is no finding, and a read the compiler's nullable flow state proves non-null is no finding. Members RhinoCommon leaves unannotated keep the documented null of their reference page.

## [01]-[REPORTS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance).Length;
```

## [02]-[KEEPS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance) is { Length: > 0 } union ? union.Length : 0;
```
