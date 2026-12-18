using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.IntermediateValue;

public sealed class GraphPartitionTests : CodeFixVerifier<IntermediateValueRule, CSharpCodeFix, CSharpCodeFixTest<IntermediateValueRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsFreshGraphOnlyConsumedAsAPartition()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Generic;
        using QuikGraph;
        using QuikGraph.Algorithms;

        internal static class Network {
            internal static int Group(IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> adjacent = new();
                _ = adjacent.AddVertexRange(vertices);
                adjacent.AddEdgeRange(pairs);
                return AlgorithmExtensions.ConnectedComponents({|TRZ3055:adjacent|}, labels);
            }
        }
        """);

    [Fact]
    public Task AllowsGraphQueriesObservedMutationsAliasingAndRepeatedSnapshots()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Generic;
        using QuikGraph;
        using QuikGraph.Algorithms;

        internal static class Network {
            internal static System.Action Deferred(Dictionary<int, int> labels, out int components) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
                System.Action populate = () => {
                    graph.AddVertex(1);
                    graph.AddEdge(new(1, 1));
                };
                components = graph.ConnectedComponents(labels);
                return populate;
            }

            internal static int Seeded(Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new SeededGraph();
                graph.AddVertex(1);
                graph.AddEdge(new(1, 1));
                return graph.ConnectedComponents(labels);
            }

            internal static int EdgeCount(IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
                graph.AddVertexRange(vertices);
                graph.AddEdgeRange(pairs);
                return graph.ConnectedComponents(labels) + graph.EdgeCount;
            }

            internal static (int Components, int Added) Added(IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
                graph.AddVertexRange(vertices);
                int added = graph.AddEdgeRange(pairs);
                return (graph.ConnectedComponents(labels), added);
            }

            internal static (int Components, IUndirectedGraph<int, SUndirectedEdge<int>> Graph) Snapshot(
                IEnumerable<int> vertices, IEnumerable<SUndirectedEdge<int>> pairs, Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
                graph.AddVertexRange(vertices);
                graph.AddEdgeRange(pairs);
                return (AlgorithmExtensions.ConnectedComponents(graph, labels), graph);
            }

            internal static (int Before, int After) Growing(IEnumerable<int> vertices, SUndirectedEdge<int> first, SUndirectedEdge<int> second, Dictionary<int, int> labels) {
                UndirectedGraph<int, SUndirectedEdge<int>> graph = new();
                graph.AddVertexRange(vertices);
                graph.AddEdge(first);
                int before = graph.ConnectedComponents(labels);
                graph.AddEdge(second);
                return (before, graph.ConnectedComponents(labels));
            }
        }

        internal sealed class SeededGraph : UndirectedGraph<int, SUndirectedEdge<int>> {
            internal SeededGraph() => AddVertex(7);
        }
        """);
}
