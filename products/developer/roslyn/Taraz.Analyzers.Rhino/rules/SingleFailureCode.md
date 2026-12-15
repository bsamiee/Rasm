# [TRZ2019]

Result compared with one failure code, test the sign.

## [01]-[REPORTS]

```csharp
static bool Collapsed(Mesh mesh, double edge) => mesh.CollapseFacesByEdgeLength(false, edge) != -1;
```

## [02]-[KEEPS]

```csharp
static bool Collapsed(Mesh mesh, double edge) => mesh.CollapseFacesByEdgeLength(false, edge) >= 0;
```
