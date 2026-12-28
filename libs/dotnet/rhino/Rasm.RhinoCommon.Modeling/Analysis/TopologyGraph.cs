using System.Collections.Generic;
using System.ComponentModel;
using QuikGraph;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What joins what in a solid, a mesh or a SubD, or among any number of curves by the ends they share. The dual joins faces, or curves, in place of vertices")]
public sealed record TopologyGraph(IUndirectedGraph<int, TaggedUndirectedEdge<int, int>> Graph, Func<TaggedUndirectedEdge<int, int>, double> Weight) {
    public Seq<Seq<int>> Components => Graph.Components;

    public IO<Option<(Seq<int> Vertices, Seq<int> Edges, double Length)>> Route(int start, int end, params Seq<int> via)
        => cancelToken.Map(token => {
            Seq<int> stops = start.Cons(via).Add(end);
            return stops.Zip(stops.Tail).TraverseM(leg => Graph.ShortestPath(leg.First, leg.Second, Weight, token)).As().Map(legs => {
                Seq<TaggedUndirectedEdge<int, int>> edges = legs.Bind(static leg => leg.Path).Strict();
                return (Vertices: edges.Scan(start, static (at, edge) => edge.GetOtherVertex(at)).Strict(),
                    Edges: edges.Map(static edge => edge.Tag).Strict(), Length: legs.Sum(static leg => leg.Distance));
            });
        });

    // --- [GRAPHS]

    public static IO<TopologyGraph> Of(Conditions conditions, Seq<GeometryBase> sources, bool dual = false)
        => sources switch {
            [Surface surface] => BrepConversion.Scoped(surface).Bind(whole => Of(conditions, [whole], dual)).Bracket(),
            [Brep brep] => Calls.OnGeometry([brep], dual
                ? IO.lift(() => Build(
                    Enumerable.Range(0, brep.Faces.Count),
                    brep.Edges.SelectMany(static edge => Across(edge.EdgeIndex, edge.AdjacentFaces())),
                    Through(face => Centroid(brep.Faces[face]), edge => brep.Edges[edge].PointAt(brep.Edges[edge].Domain.Mid))))
                : IO.lift(() => Build(
                    Enumerable.Range(0, brep.Vertices.Count),
                    brep.Edges.Select(static edge => Edge(edge.StartVertex.VertexIndex, edge.EndVertex.VertexIndex, edge.EdgeIndex)),
                    edge => Passable(brep.Edges[edge.Tag].GetLength())))),
            [Mesh mesh] => Calls.OnGeometry([mesh], dual
                ? IO.lift(() => Build(
                    Enumerable.Range(0, mesh.Faces.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).SelectMany(edge => Across(edge, mesh.TopologyEdges.GetConnectedFaces(edge))),
                    Through(face => Some(mesh.Faces.GetFaceCenter(face)), edge => mesh.TopologyEdges.EdgeLine(edge).PointAt(0.5))))
                : IO.lift(() => Build(
                    Enumerable.Range(0, mesh.TopologyVertices.Count),
                    Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => (Ends: mesh.TopologyEdges.GetTopologyVertices(edge), Tag: edge))
                        .Select(static edge => Edge(edge.Ends.I, edge.Ends.J, edge.Tag)),
                    edge => Passable(mesh.TopologyEdges.EdgeLine(edge.Tag).Length)))),
            [SubD subd] => Calls.OnGeometry([subd], dual
                ? IO.lift(() => Build(
                    subd.Faces.Select(static face => unchecked((int)face.Id)),
                    subd.Edges.SelectMany(static edge => Across(unchecked((int)edge.Id), Enumerable.Range(0, edge.FaceCount).Select(index => unchecked((int)edge.FaceAt(index).Id)))),
                    Through(face => Some(subd.Faces.Find(unchecked((uint)face)).ControlNetCenterPoint), edge => subd.Edges.Find(unchecked((uint)edge)).ControlNetLine.PointAt(0.5))))
                : IO.lift(() => Build(
                    subd.Vertices.Select(static vertex => unchecked((int)vertex.Id)),
                    subd.Edges.Select(static edge => Edge(unchecked((int)edge.RelativeVertexAt(0).Id), unchecked((int)edge.RelativeVertexAt(1).Id), unchecked((int)edge.Id))),
                    edge => Passable(subd.Edges.Find(unchecked((uint)edge.Tag)).ControlNetLine.Length)))),
            _ => Calls.OnGeometry(sources,
                from curves in IO.lift(Shapes<Curve>.Typed(sources))
                from ends in IO.lift(() => curves.Bind(static curve => Seq(curve.PointAtStart, curve.PointAtEnd)).Strict())
                from near in Search.Within(ends, ends, conditions.Tolerances.Absolute)
                select Network(curves, near, dual)),
        };

    internal static ForestDisjointSet<int> Partition(IEnumerable<int> elements, IEnumerable<(int First, int Second)> pairs) {
        ForestDisjointSet<int> components = new();
        toSeq(elements).Iter(components.MakeSet);
        toSeq(pairs).Iter(pair => ignore(components.Union(pair.First, pair.Second)));
        return components;
    }

    internal static Seq<int> Numbered(ForestDisjointSet<int> sets, int count) {
        int[] roots = [.. Enumerable.Range(0, count).Select(sets.FindSet)];
        FrozenDictionary<int, int> numbers = roots.Distinct().Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
        return toSeq(roots.Select(root => numbers[root])).Strict();
    }

    private static TopologyGraph Network(Seq<Curve> curves, Seq<Seq<int>> near, bool dual) {
        ForestDisjointSet<int> ends = Partition(Enumerable.Range(0, near.Count),
            near.SelectMany(static (found, end) => found.Filter(other => other > end).Map(other => (end, other))));
        Seq<int> joints = Numbered(ends, near.Count);
        Seq<(int Start, int End)> spans = curves.Map((_, curve) => (Start: joints[2 * curve], End: joints[2 * curve + 1])).Strict();
        Func<int, double> length = memoUnsafe((int curve) => Passable(curves[curve].GetLength()));
        return dual
            ? Build(
                Enumerable.Range(0, curves.Count),
                spans.SelectMany(static (span, curve) => Seq(span.Start, span.End).Distinct().Map(joint => (Joint: joint, Curve: curve)))
                    .GroupBy(static end => end.Joint, static end => end.Curve)
                    .SelectMany(static joint => Across(joint.Key, joint)),
                edge => (length(edge.Source) + length(edge.Target)) / 2d)
            : Build(
                Enumerable.Range(0, ends.SetCount),
                spans.Map(static (span, curve) => Edge(span.Start, span.End, curve)),
                edge => length(edge.Tag));
    }

    // --- [BUILDING]

    private static TopologyGraph Build(IEnumerable<int> vertices, IEnumerable<TaggedUndirectedEdge<int, int>> edges, Func<TaggedUndirectedEdge<int, int>, double> weight) {
        UndirectedGraph<int, TaggedUndirectedEdge<int, int>> graph = new(allowParallelEdges: true);
        _ = graph.AddVertexRange(vertices);
        _ = graph.AddEdgeRange(edges);
        FrozenDictionary<(int, int, int), double> weights = graph.Edges.ToFrozenDictionary(static edge => (edge.Source, edge.Target, edge.Tag), weight);
        return new(graph.ToArrayUndirectedGraph(), edge => weights[(edge.Source, edge.Target, edge.Tag)]);
    }

    private static TaggedUndirectedEdge<int, int> Edge(int first, int second, int tag) => new(int.Min(first, second), int.Max(first, second), tag);

    private static IEnumerable<TaggedUndirectedEdge<int, int>> Across(int tag, IEnumerable<int> meeting)
        => meeting.Distinct().ToArray() switch {
            [var first, var second] => [Edge(first, second, tag)],
            [_, _, _, ..] and var faces => faces.Subsets(2).Select(pair => Edge(pair[0], pair[1], tag)),
            _ => [],
        };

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
