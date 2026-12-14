# [TRZ3028]

Temporary undirected graphs store every edge even when callers need only the connected partition.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `GraphPartition`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `GraphPartitionRule`             |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

```csharp
UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
graph.AddVertexRange(vertices);
graph.AddEdgeRange(pairs);
int count = graph.ConnectedComponents(labels);
```

Register each distinct vertex with QuikGraph's `ForestDisjointSet<T>`, then union the endpoint pairs. Isolated vertices remain separate. Use the set count and derive dense labels in vertex order when callers observe those labels. The representative selected by union by rank can differ from the earliest vertex in the set.

Validate both endpoints before unioning to preserve QuikGraph's `VertexNotFoundException`. When replacing `AddEdgeRange`, materialize the edge source before validation if callers depend on enumeration completing before an invalid edge is reported.

## [03]-[ACCEPTS]

Graphs serving adjacency, paths, edge counts, or observed mutation results need their own graph contract. Directed reachability and strongly connected components retain edge direction and require different algorithms.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` retains every edge only to find connected components, union the pairs with `ForestDisjointSet<T>`
```
