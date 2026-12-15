# [TRZ2034]

Result documented as null on failure used with no test, test it first.

## [01]-[REPORTS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance).Length;
```

## [02]-[KEEPS]

```csharp
static int Pieces(Brep[] solids, double tolerance) => Brep.CreateBooleanUnion(solids, tolerance) is { Length: > 0 } union ? union.Length : 0;
```
