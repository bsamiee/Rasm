using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Document.Units;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TopologyGraph(IUndirectedGraph<int, TaggedUndirectedEdge<int, int>> Graph, Func<TaggedUndirectedEdge<int, int>, double> Weight) {
    public Seq<Seq<int>> ConnectedComponents() {
        Dictionary<int, int> component = [with(Graph.VertexCount)];
        Graph.ConnectedComponents(component);
        return toSeq(Graph.Vertices.GroupBy(vertex => component[vertex], static (_, vertices) => toSeq(vertices).Strict())).Strict();
    }

    internal static TopologyGraph Of(IEnumerable<int> vertices, IEnumerable<TaggedUndirectedEdge<int, int>> edges, Func<TaggedUndirectedEdge<int, int>, double> weight) {
        UndirectedGraph<int, TaggedUndirectedEdge<int, int>> graph = new(allowParallelEdges: true);
        _ = graph.AddVertexRange(vertices);
        _ = graph.AddEdgeRange(edges);
        return new(graph, memoUnsafe(weight));
    }

    internal static TaggedUndirectedEdge<int, int> Edge(int a, int b, int tag) => new(int.Min(a, b), int.Max(a, b), tag);

    internal static IEnumerable<TaggedUndirectedEdge<int, int>> Across(int tag, IEnumerable<int> meeting)
        => meeting.Subsets(2).Select(pair => Edge(pair[0], pair[1], tag));
}

[SmartEnum]
public sealed partial class Adjacency {
    public static readonly Adjacency Primal = new(
        static brep => TopologyGraph.Of(
            Enumerable.Range(0, brep.Vertices.Count),
            brep.Edges.Select(static edge => TopologyGraph.Edge(edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, edge.EdgeIndex)),
            edge => brep.Edges[edge.Tag].GetLength()),
        static mesh => TopologyGraph.Of(
            Enumerable.Range(0, mesh.TopologyVertices.Count),
            Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => (Ends: mesh.TopologyEdges.GetTopologyVertices(edge), Tag: edge)).Select(static edge => TopologyGraph.Edge(edge.Ends.I, edge.Ends.J, edge.Tag)),
            edge => mesh.TopologyEdges.EdgeLine(edge.Tag).Length),
        static subd => TopologyGraph.Of(
            subd.Vertices.Select(static vertex => (int)vertex.Id),
            subd.Edges.Select(static edge => TopologyGraph.Edge((int)edge.RelativeVertexAt(0).Id, (int)edge.RelativeVertexAt(1).Id, (int)edge.Id)),
            edge => subd.Edges.Find((uint)edge.Tag).ControlNetLine.Length),
        static network => TopologyGraph.Of(
            Enumerable.Range(0, network.Joints),
            network.Ends.Map(static (ends, curve) => TopologyGraph.Edge(ends.Start, ends.End, curve)),
            edge => network.Curves[edge.Tag].GetLength()));

    public static readonly Adjacency Dual = new(
        static brep => TopologyGraph.Of(
            Enumerable.Range(0, brep.Faces.Count),
            brep.Edges.SelectMany(static edge => TopologyGraph.Across(edge.EdgeIndex, edge.AdjacentFaces())),
            edge => brep.Edges[edge.Tag].GetLength()),
        static mesh => TopologyGraph.Of(
            Enumerable.Range(0, mesh.Faces.Count),
            Enumerable.Range(0, mesh.TopologyEdges.Count).SelectMany(edge => TopologyGraph.Across(edge, mesh.TopologyEdges.GetConnectedFaces(edge))),
            edge => mesh.TopologyEdges.EdgeLine(edge.Tag).Length),
        static subd => TopologyGraph.Of(
            subd.Faces.Select(static face => (int)face.Id),
            subd.Edges.Where(static edge => edge.FaceCount is 2).Select(static edge => TopologyGraph.Edge((int)edge.FaceAt(0).Id, (int)edge.FaceAt(1).Id, (int)edge.Id)),
            edge => subd.Edges.Find((uint)edge.Tag).ControlNetLine.Length),
        static network => TopologyGraph.Of(
            Enumerable.Range(0, network.Curves.Count),
            network.Ends.SelectMany(static (ends, curve) => Seq(ends.Start, ends.End).Distinct().Map(joint => (Joint: joint, Curve: curve)))
                .GroupBy(static end => end.Joint, static end => end.Curve).SelectMany(static joint => TopologyGraph.Across(joint.Key, joint)),
            edge => (network.Curves[edge.Source].GetLength() + network.Curves[edge.Target].GetLength()) / 2d));

    [UseDelegateFromConstructor]
    internal partial TopologyGraph OfBrep(Brep brep);

    [UseDelegateFromConstructor]
    internal partial TopologyGraph OfMesh(Mesh mesh);

    [UseDelegateFromConstructor]
    internal partial TopologyGraph OfSubD(SubD subd);

    [UseDelegateFromConstructor]
    internal partial TopologyGraph OfNetwork((Seq<Curve> Curves, Seq<(int Start, int End)> Ends, int Joints) network);
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record TopologySource {
    public sealed record BrepTopology(Brep Brep) : TopologySource;

    public sealed record MeshTopology(Mesh Mesh) : TopologySource;

    public sealed record SubDTopology(SubD SubD) : TopologySource;

    public sealed record CurveNetwork(Seq<Curve> Curves) : TopologySource;

    public IO<TopologyGraph> Graph(Tolerances tolerances, Adjacency adjacency)
        => IO.lift(() => Switch(
            (Tolerances: tolerances, Adjacency: adjacency),
            brepTopology: static (at, of) => at.Adjacency.OfBrep(of.Brep),
            meshTopology: static (at, of) => at.Adjacency.OfMesh(of.Mesh),
            subDTopology: static (at, of) => at.Adjacency.OfSubD(of.SubD),
            curveNetwork: static (at, of) => at.Adjacency.OfNetwork(Joined(at.Tolerances, of.Curves))));

    private static (Seq<Curve> Curves, Seq<(int Start, int End)> Ends, int Joints) Joined(Tolerances tolerances, Seq<Curve> curves) {
        Seq<Point3d> ends = curves.Bind(static curve => Seq(curve.PointAtStart, curve.PointAtEnd)).Strict();
        IEnumerable<int[]> found = RTree.Point3dClosestPoints(ends, ends, tolerances.Absolute);
        using IDisposable? tree = found as IDisposable;
        ForestDisjointSet<int> components = new(ends.Count);
        Enumerable.Range(0, ends.Count).ForEach(components.MakeSet);
        found.ForEach((neighbors, point) => neighbors.Where(other => other > point).ForEach(other => components.Union(point, other)));
        int[] roots = [.. Enumerable.Range(0, ends.Count).Select(components.FindSet)];
        Dictionary<int, int> labels = roots.Distinct().Index().ToDictionary(static root => root.Item, static root => root.Index);
        return (curves, curves.Map((_, index) => (Start: labels[roots[2 * index]], End: labels[roots[(2 * index) + 1]])).Strict(), components.SetCount);
    }
}
