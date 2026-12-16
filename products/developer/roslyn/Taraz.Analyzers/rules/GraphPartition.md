# [TRZ3028]

Graph built solely for its connected components.

The graph must receive its vertices and edges in the block that computes the partition. Work inside another function belongs to a separate execution.

## [01]-[REPORTS]

```csharp
internal static int Group(IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
    UndirectedGraph<int, SUndirectedEdge<int>> adjacent = new();
    adjacent.AddVertexRange(vertices);
    adjacent.AddEdgeRange(pairs);
    return adjacent.ConnectedComponents(labels);
}
```

## [02]-[KEEPS]

```csharp
internal static (int Components, IUndirectedGraph<int, SUndirectedEdge<int>> Graph) Group(
    IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
    UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
    graph.AddVertexRange(vertices);
    graph.AddEdgeRange(pairs);
    return (graph.ConnectedComponents(labels), graph);
}
```
