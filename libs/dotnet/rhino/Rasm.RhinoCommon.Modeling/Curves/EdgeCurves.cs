using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [MODELS] --------------------------------------------------------------------------

public closed record EdgeFilter {
    public sealed record All : EdgeFilter;

    public sealed record Valence(EdgeAdjacency Adjacency) : EdgeFilter;

    public sealed record Face(int Index) : EdgeFilter;

    public sealed record Loop(int Index) : EdgeFilter;
}

public sealed record EdgeCurves(EdgeFilter Filter) : IOperation<GeometryBase, Shapes<Curve>> {
    public Option<CurveCombination.Joined> Join { get; init; }

    public IO<Shapes<Curve>> Run(Conditions conditions, GeometryBase geometry)
        => Products.OnGeometry([geometry],
            (from edges in Edges(conditions, geometry)
             from curves in Products.Transfer(edges.Map(static edge => Products.Of(edge.Curve)))
             let pieces = new Shapes<Curve>(curves) { Sources = edges.Map(static edge => Seq(edge.Index)).Strict() }
             from made in Join.Match(Some: joined => Joined(conditions, joined, pieces), None: () => IO.pure(pieces))
             select made).Bracket());

    // --- [EDGES]

    private IO<Seq<(int Index, Func<Curve?> Curve)>> Edges(Conditions conditions, GeometryBase geometry)
        => geometry switch {
            Brep brep => IO.lift(() => Brepped(brep)),
            Mesh mesh => IO.lift(() => Meshed(mesh)),
            SubD subd => IO.lift(() => Subdivided(subd)),
            var other => Products.Acquired(new BrepConversion().Run(conditions, other).Bind(static converted => converted.Only)).Bind(brep => IO.lift(() => Brepped(brep))),
        };

    private Fin<Seq<(int Index, Func<Curve?> Curve)>> Brepped(Brep brep)
        => (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(brep.Edges)),
                EdgeFilter.Valence { Adjacency: var adjacency } => Fin.Succ(toSeq(brep.Edges).Filter(edge => edge.Valence == adjacency)),
                EdgeFilter.Face { Index: var face } => brep.Within(ComponentIndexType.BrepFace, [face]).Map(_ => toSeq(brep.Faces[face].AdjacentEdges()).Map(edge => brep.Edges[edge])),
                EdgeFilter.Loop { Index: var loop } => brep.Within(ComponentIndexType.BrepLoop, [loop]).Map(_ => toSeq(brep.Loops[loop].Trims).Choose(static trim => Optional(trim.Edge))),
            })
            .Map(static edges => edges.Map(static edge => (Index: edge.EdgeIndex, Curve: (Func<Curve?>)edge.DuplicateCurve)).Strict());

    private Fin<Seq<(int Index, Func<Curve?> Curve)>> Meshed(Mesh mesh)
        => (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(Range(0, mesh.TopologyEdges.Count))),
                EdgeFilter.Valence { Adjacency: var adjacency } => Fin.Succ(toSeq(Range(0, mesh.TopologyEdges.Count)).Filter(edge => Adjacent(mesh.TopologyEdges.GetConnectedFaces(edge).Length) == adjacency)),
                EdgeFilter.Face { Index: var face } => mesh.Within(ComponentIndexType.MeshFace, [face]).Map(_ => toSeq(mesh.TopologyEdges.GetEdgesForFace(face))),
                EdgeFilter.Loop => Fault.Of(RhinoReason.Mismatched, (Filter, mesh.ObjectType)),
            })
            .Map(edges => edges.Map(edge => (Index: edge, Curve: (Func<Curve?>)(() => new LineCurve(mesh.TopologyEdges.EdgeLine(edge))))).Strict());

    private Fin<Seq<(int Index, Func<Curve?> Curve)>> Subdivided(SubD subd)
        => (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(subd.Edges)),
                EdgeFilter.Valence { Adjacency: var adjacency } => Fin.Succ(toSeq(subd.Edges).Filter(edge => Adjacent(edge.FaceCount) == adjacency)),
                EdgeFilter.Face { Index: var face } => subd.Within(ComponentIndexType.SubdFace, [face])
                    .Map(_ => subd.Faces.Find((uint)face))
                    .Map(static found => toSeq(Range(0, found.EdgeCount)).Map(at => found.EdgeAt(at))),
                EdgeFilter.Loop => Fault.Of(RhinoReason.Mismatched, (Filter, subd.ObjectType)),
            })
            .Map(static edges => edges.Map(static edge => (Index: (int)edge.Id, Curve: (Func<Curve?>)(() => edge.ToNurbsCurve(clampEnds: true)))).Strict());

    private static EdgeAdjacency Adjacent(int faces)
        => faces switch {
            0 => EdgeAdjacency.None,
            1 => EdgeAdjacency.Naked,
            2 => EdgeAdjacency.Interior,
            _ => EdgeAdjacency.NonManifold,
        };

    // --- [JOINS]

    private static IO<Shapes<Curve>> Joined(Conditions conditions, CurveCombination.Joined join, Shapes<Curve> pieces)
        => join.Run(conditions, pieces.Values)
            .Map(joined => joined with { Sources = joined.Sources.Map(inputs => inputs.Bind(input => pieces.Sources[input])).Strict() })
            .Ensuring(IO.lift(pieces.Dispose));
}
