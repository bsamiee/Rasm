# [TRZ3036]

Cosine distance invalidates k-d tree pruning.

A local selects cosine distance when every reaching definition resolves to the cosine member. A branch that can choose another metric remains open.

## [01]-[REPORTS]

```csharp
KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.CosineDistance);
```

## [02]-[KEEPS]

```csharp
KDTree<double, double, int> tree = KDTree.Create(points, nodes, DistanceMetrics.EuclideanDistance);
double angle = KDTree.CosineDistance(points[0], points[1]);
```
