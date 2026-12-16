using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TopologyGraph(IUndirectedGraph<int, TaggedUndirectedEdge<int, int>> Graph, Func<TaggedUndirectedEdge<int, int>, double> Weight) {
    public Seq<Seq<int>> Components {
        get {
            Dictionary<int, int> labels = [with(Graph.VertexCount)];
            _ = Graph.ConnectedComponents(labels);
            return toSeq(Graph.Vertices.GroupBy(vertex => labels[vertex], static (_, vertices) => toSeq(vertices).Strict())).Strict();
        }
    }

    internal static TopologyGraph Of(IEnumerable<int> vertices, IEnumerable<TaggedUndirectedEdge<int, int>> edges, Func<TaggedUndirectedEdge<int, int>, double> weight) {
        UndirectedGraph<int, TaggedUndirectedEdge<int, int>> graph = new(allowParallelEdges: true);
        _ = graph.AddVertexRange(vertices);
        _ = graph.AddEdgeRange(edges);
        FrozenDictionary<(int, int, int), double> weights = graph.Edges.ToFrozenDictionary(static edge => (edge.Source, edge.Target, edge.Tag), weight);
        return new(graph.ToArrayUndirectedGraph(), edge => weights[(edge.Source, edge.Target, edge.Tag)]);
    }

    internal static TaggedUndirectedEdge<int, int> Edge(int first, int second, int tag) => new(int.Min(first, second), int.Max(first, second), tag);

    internal static IEnumerable<TaggedUndirectedEdge<int, int>> Across(int tag, IEnumerable<int> meeting) => meeting.Distinct().ToArray() switch {
            [var first, var second] => [Edge(first, second, tag)],
            [_, _, _, ..] and var faces => faces.Subsets(2).Select(pair => Edge(pair[0], pair[1], tag)),
            _ => [],
        };
}

[SmartEnum]
public sealed partial class Adjacency {
    public static readonly Adjacency Primal = new();
    public static readonly Adjacency Dual = new();
}

public closed record TopologySource {
    public sealed record OfBrep(Brep Brep) : TopologySource;
    public sealed record OfMesh(Mesh Mesh) : TopologySource;
    public sealed record OfSubD(SubD SubD) : TopologySource;
    public sealed record OfCurves(Seq<Curve> Curves) : TopologySource;

    // --- [GRAPHS]

    public IO<TopologyGraph> Graph(Conditions conditions, Adjacency adjacency)
        => this switch {
            OfBrep of => Products.OnGeometry([of.Brep], IO.lift(() => adjacency.Switch(
                of.Brep,
                primal: static brep => TopologyGraph.Of(
                    Enumerable.Range(0, brep.Vertices.Count),
                    brep.Edges.Select(static edge => TopologyGraph.Edge(edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, edge.EdgeIndex)),
                    edge => Passable(brep.Edges[edge.Tag].GetLength())),
                dual: static brep => TopologyGraph.Of(
                    Enumerable.Range(0, brep.Faces.Count),
                    brep.Edges.SelectMany(static edge => TopologyGraph.Across(edge.EdgeIndex, edge.AdjacentFaces())),
                    Through(face => Centroid(brep.Faces[face]), edge => brep.Edges[edge].PointAt(brep.Edges[edge].Domain.Mid)))))),
            OfMesh of => Products.OnGeometry([of.Mesh], IO.lift(() => adjacency.Switch(
                of.Mesh,
                primal: static mesh => TopologyGraph.Of(
                    Enumerable.Range(0, mesh.TopologyVertices.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => (Ends: mesh.TopologyEdges.GetTopologyVertices(edge), Tag: edge))
                        .Select(static edge => TopologyGraph.Edge(edge.Ends.I, edge.Ends.J, edge.Tag)),
                    edge => Passable(mesh.TopologyEdges.EdgeLine(edge.Tag).Length)),
                dual: static mesh => TopologyGraph.Of(
                    Enumerable.Range(0, mesh.Faces.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).SelectMany(edge => TopologyGraph.Across(edge, mesh.TopologyEdges.GetConnectedFaces(edge))),
                    Through(face => Some(mesh.Faces.GetFaceCenter(face)), edge => mesh.TopologyEdges.EdgeLine(edge).PointAt(0.5)))))),
            OfSubD of => Products.OnGeometry([of.SubD], IO.lift(() => adjacency.Switch(
                of.SubD,
                primal: static subd => TopologyGraph.Of(
                    subd.Vertices.Select(static vertex => (int)vertex.Id),
                    subd.Edges.Select(static edge => TopologyGraph.Edge((int)edge.RelativeVertexAt(0).Id, (int)edge.RelativeVertexAt(1).Id, (int)edge.Id)),
                    edge => Passable(subd.Edges.Find((uint)edge.Tag).ControlNetLine.Length)),
                dual: static subd => TopologyGraph.Of(
                    subd.Faces.Select(static face => (int)face.Id),
                    subd.Edges.SelectMany(static edge => TopologyGraph.Across((int)edge.Id, Enumerable.Range(0, edge.FaceCount).Select(index => (int)edge.FaceAt(index).Id))),
                    Through(face => Some(subd.Faces.Find((uint)face).ControlNetCenterPoint), edge => subd.Edges.Find((uint)edge).ControlNetLine.PointAt(0.5)))))),
            OfCurves { Curves: var curves } => Products.OnGeometry(curves.Map(static GeometryBase (curve) => curve),
                IO.lift(() => curves.Bind(static curve => Seq(curve.PointAtStart, curve.PointAtEnd)).Strict())
                    .Bind(ends => Search.Neighbors(ends, ends, new Proximity.Radius(conditions.Tolerances.Absolute)))
                    .Map(near => Network(curves, near, adjacency))),
        };

    // --- [CURVES]

    private static TopologyGraph Network(Seq<Curve> curves, Seq<Seq<int>> near, Adjacency adjacency) {
        UndirectedGraph<int, SUndirectedEdge<int>> ends = new();
        _ = ends.AddVertexRange(Enumerable.Range(0, near.Count));
        _ = ends.AddEdgeRange(near.SelectMany(static (found, end) => found.Filter(other => other > end).Map(other => new SUndirectedEdge<int>(end, other))));
        Dictionary<int, int> labels = [with(near.Count)];
        int joints = ends.ConnectedComponents(labels);
        Seq<(int Start, int End)> spans = curves.Map((_, curve) => (Start: labels[2 * curve], End: labels[2 * curve + 1])).Strict();
        Func<int, double> length = memoUnsafe((int curve) => Passable(curves[curve].GetLength()));
        return adjacency.Switch(
            (Curves: curves.Count, Spans: spans, Joints: joints, Length: length),
            primal: static network => TopologyGraph.Of(
                Enumerable.Range(0, network.Joints),
                network.Spans.Map(static (span, curve) => TopologyGraph.Edge(span.Start, span.End, curve)),
                edge => network.Length(edge.Tag)),
            dual: static network => TopologyGraph.Of(
                Enumerable.Range(0, network.Curves),
                network.Spans.SelectMany(static (span, curve) => Seq(span.Start, span.End).Distinct().Map(joint => (Joint: joint, Curve: curve)))
                    .GroupBy(static end => end.Joint, static end => end.Curve)
                    .SelectMany(static joint => TopologyGraph.Across(joint.Key, joint)),
                edge => (network.Length(edge.Source) + network.Length(edge.Target)) / 2d));
    }

    // --- [WEIGHTS]

    private static Func<TaggedUndirectedEdge<int, int>, double> Through(Func<int, Option<Point3d>> center, Func<int, Point3d> joint) {
        Func<int, Option<Point3d>> centers = memoUnsafe(center);
        Func<int, Point3d> junctions = memoUnsafe(joint);
        return edge => (
            from source in centers(edge.Source)
            from target in centers(edge.Target)
            let at = junctions(edge.Tag)
            select Passable(source.DistanceTo(at) + at.DistanceTo(target))).IfNone(double.PositiveInfinity);
    }

    private static Option<Point3d> Centroid(BrepFace face) {
        using Brep single = face.DuplicateFace(duplicateMeshes: false);
        using AreaMassProperties? mass = AreaMassProperties.Compute(single, area: true, firstMoments: true, secondMoments: false, productMoments: false);
        return Optional(mass).Map(static found => found.Centroid);
    }

    private static double Passable(double length) => length is > 0d and < double.PositiveInfinity ? length : double.PositiveInfinity;
}
