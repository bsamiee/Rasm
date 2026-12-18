# [TRZ2019]

Rhino returns `-1` for a general collapse failure and `-2` when the operation would collapse every edge. Test the result's sign when both failures use the same recovery. Compare with an exact code when the recovery depends on the reason.

## [01]-[REPORTS]

```csharp
static bool Failed(Mesh mesh, double edge) {
    int count = mesh.CollapseFacesByEdgeLength(false, edge);
    return count == -1 && count == -2;
}
```

## [02]-[KEEPS]

```csharp
static bool Failed(Mesh mesh, double edge) => mesh.CollapseFacesByEdgeLength(false, edge) < 0;

static bool WouldCollapseAll(Mesh mesh, double edge) => mesh.CollapseFacesByEdgeLength(false, edge) == -2;
```
