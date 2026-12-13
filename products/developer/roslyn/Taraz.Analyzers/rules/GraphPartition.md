# [TRZ3028]

Temporary undirected graphs store every edge even when callers need only the connected partition.

## [01]-[REFUSES]

```csharp
UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
graph.AddVertexRange(vertices);
graph.AddEdgeRange(pairs);
int count = graph.ConnectedComponents(labels);
```

Register each distinct vertex with QuikGraph's `ForestDisjointSet<T>`, then union the endpoint pairs. Isolated vertices remain separate. Use the set count and derive dense labels in vertex order when callers observe those labels. The representative selected by union by rank can differ from the earliest vertex in the set.

Validate both endpoints before unioning to preserve QuikGraph's `VertexNotFoundException`. When replacing `AddEdgeRange`, materialize the edge source before validation if callers depend on enumeration completing before an invalid edge is reported.

## [02]-[ACCEPTS]

Graphs serving adjacency, paths, edge counts, or observed mutation results need their own graph contract. Directed reachability and strongly connected components retain edge direction and require different algorithms.
