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

    internal static TopologyGraph Of((IEnumerable<int> Vertices, IEnumerable<TaggedUndirectedEdge<int, int>> Edges) parts, Func<TaggedUndirectedEdge<int, int>, double> weight) {
        UndirectedGraph<int, TaggedUndirectedEdge<int, int>> graph = new(allowParallelEdges: true);
        _ = graph.AddVertexRange(parts.Vertices);
        _ = graph.AddEdgeRange(parts.Edges);
        return new(graph, memoUnsafe(weight));
    }

    internal static TaggedUndirectedEdge<int, int> Edge(int a, int b, int tag) => new(int.Min(a, b), int.Max(a, b), tag);

    internal static IEnumerable<TaggedUndirectedEdge<int, int>> Across(int tag, IEnumerable<int> meeting)
        => meeting.Subsets(2).Select(pair => Edge(pair[0], pair[1], tag));
}

[SmartEnum(MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Adjacency {
    public static readonly Adjacency Primal = new();
    public static readonly Adjacency Dual = new();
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
            brepTopology: static (at, of) => Of(of.Brep, at.Adjacency),
            meshTopology: static (at, of) => Of(of.Mesh, at.Adjacency),
            subDTopology: static (at, of) => Of(of.SubD, at.Adjacency),
            curveNetwork: static (at, of) => Of(of.Curves, Joined(at.Tolerances, of.Curves), at.Adjacency)));

    internal static TopologyGraph Of(Brep brep, Adjacency adjacency)
        => TopologyGraph.Of(
            adjacency.Switch(
                brep,
                primal: static brep => (
                    Enumerable.Range(0, brep.Vertices.Count),
                    brep.Edges.Select(static edge => TopologyGraph.Edge(edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, edge.EdgeIndex))),
                dual: static brep => (
                    Enumerable.Range(0, brep.Faces.Count),
                    brep.Edges.SelectMany(static edge => TopologyGraph.Across(edge.EdgeIndex, edge.AdjacentFaces())))),
            adjacency.Switch<Brep, Func<TaggedUndirectedEdge<int, int>, double>>(
                brep,
                primal: static brep => edge => Passable(brep.Edges[edge.Tag]),
                dual: static brep => Across(face => Centroid(brep.Faces[face]), edge => brep.Edges[edge].PointAt(brep.Edges[edge].Domain.Mid))));

    private static TopologyGraph Of(Mesh mesh, Adjacency adjacency)
        => TopologyGraph.Of(
            adjacency.Switch(
                mesh,
                primal: static mesh => (
                    Enumerable.Range(0, mesh.TopologyVertices.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => (Ends: mesh.TopologyEdges.GetTopologyVertices(edge), Tag: edge)).Select(static edge => TopologyGraph.Edge(edge.Ends.I, edge.Ends.J, edge.Tag))),
                dual: static mesh => (
                    Enumerable.Range(0, mesh.Faces.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).SelectMany(edge => TopologyGraph.Across(edge, mesh.TopologyEdges.GetConnectedFaces(edge))))),
            adjacency.Switch<Mesh, Func<TaggedUndirectedEdge<int, int>, double>>(
                mesh,
                primal: static mesh => edge => mesh.TopologyEdges.EdgeLine(edge.Tag).Length,
                dual: static mesh => Across(face => Some(mesh.Faces.GetFaceCenter(face)), edge => mesh.TopologyEdges.EdgeLine(edge).PointAt(0.5))));

    private static TopologyGraph Of(SubD subd, Adjacency adjacency)
        => TopologyGraph.Of(
            adjacency.Switch(
                subd,
                primal: static subd => (
                    subd.Vertices.Select(static vertex => (int)vertex.Id),
                    subd.Edges.Select(static edge => TopologyGraph.Edge((int)edge.RelativeVertexAt(0).Id, (int)edge.RelativeVertexAt(1).Id, (int)edge.Id))),
                dual: static subd => (
                    subd.Faces.Select(static face => (int)face.Id),
                    subd.Edges.Where(static edge => edge.FaceCount is 2).Select(static edge => TopologyGraph.Edge((int)edge.FaceAt(0).Id, (int)edge.FaceAt(1).Id, (int)edge.Id)))),
            adjacency.Switch<SubD, Func<TaggedUndirectedEdge<int, int>, double>>(
                subd,
                primal: static subd => edge => subd.Edges.Find((uint)edge.Tag).ControlNetLine.Length,
                dual: static subd => Across(face => Some(subd.Faces.Find((uint)face).ControlNetCenterPoint), edge => subd.Edges.Find((uint)edge).ControlNetLine.PointAt(0.5))));

    private static TopologyGraph Of(Seq<Curve> curves, (Seq<(int Start, int End)> Ends, int Joints) network, Adjacency adjacency) {
        Func<int, double> length = memoUnsafe((int curve) => Passable(curves[curve]));
        return adjacency.Switch(
            (Curves: curves.Count, network.Ends, network.Joints, Length: length),
            primal: static network => TopologyGraph.Of(
                (Enumerable.Range(0, network.Joints), network.Ends.Map(static (ends, curve) => TopologyGraph.Edge(ends.Start, ends.End, curve))),
                edge => network.Length(edge.Tag)),
            dual: static network => TopologyGraph.Of(
                (Enumerable.Range(0, network.Curves), network.Ends.SelectMany(static (ends, curve) => Seq(ends.Start, ends.End).Distinct().Map(joint => (Joint: joint, Curve: curve)))
                    .GroupBy(static end => end.Joint, static end => end.Curve).SelectMany(static joint => TopologyGraph.Across(joint.Key, joint))),
                edge => (network.Length(edge.Source) + network.Length(edge.Target)) / 2d));
    }

    private static Func<TaggedUndirectedEdge<int, int>, double> Across(Func<int, Option<Point3d>> center, Func<int, Point3d> joint) {
        Func<int, Option<Point3d>> centers = memoUnsafe(center);
        return edge => (
            from source in centers(edge.Source)
            from target in centers(edge.Target)
            let at = joint(edge.Tag)
            select Passable(source.DistanceTo(at) + at.DistanceTo(target))).IfNone(double.PositiveInfinity);
    }

    private static Option<Point3d> Centroid(BrepFace face) {
        using Brep single = face.DuplicateFace(duplicateMeshes: false);
        using AreaMassProperties? mass = AreaMassProperties.Compute(single, area: true, firstMoments: true, secondMoments: false, productMoments: false);
        return Optional(mass).Map(static found => found.Centroid);
    }

    private static double Passable(double length) => length is > 0d and < double.PositiveInfinity ? length : double.PositiveInfinity;

    private static double Passable(Curve curve) => Passable(curve.GetLength());

    private static (Seq<(int Start, int End)> Ends, int Joints) Joined(Tolerances tolerances, Seq<Curve> curves) {
        Seq<Point3d> ends = curves.Bind(static curve => Seq(curve.PointAtStart, curve.PointAtEnd)).Strict();
        IEnumerable<int[]> found = RTree.Point3dClosestPoints(ends, ends, tolerances.Absolute);
        using IDisposable? tree = found as IDisposable;
        ForestDisjointSet<int> components = new(ends.Count);
        Enumerable.Range(0, ends.Count).ForEach(components.MakeSet);
        found.ForEach((neighbors, point) => neighbors.Where(other => other > point).ForEach(other => components.Union(point, other)));
        int[] roots = [.. Enumerable.Range(0, ends.Count).Select(components.FindSet)];
        Dictionary<int, int> labels = roots.Distinct().Index().ToDictionary(static root => root.Item, static root => root.Index);
        return (curves.Map((_, index) => (Start: labels[roots[2 * index]], End: labels[roots[2 * index + 1]])).Strict(), components.SetCount);
    }
}
