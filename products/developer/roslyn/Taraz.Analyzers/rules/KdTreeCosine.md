# [TRZ3036]

Supercluster.KDTree.Net estimates a subtree's closest point by clamping the query coordinates to its bounds. Cosine distance can be smaller at another point in the subtree, so a nearest-neighbor search can discard the actual nearest point.

## [01]-[REFUSES]

```csharp
KDTree.Create(points, nodes, DistanceMetrics.CosineDistance);
```

Diagnostics point to the cosine metric in factories, constructors, and metric setters. Use `EuclideanDistance` on nonzero unit vectors to preserve cosine ordering. The package returns squared Euclidean distances, which are twice the cosine distances for unit vectors. Convert thresholds when callers use them.

## [02]-[ACCEPTS]

Pairwise cosine comparisons do not prune subtrees. The rule accepts other metrics and user-supplied delegates with unknown behavior.
