using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;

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

    public bool ClampEnds { get; init; } = true;

    public IO<Shapes<Curve>> Run(Conditions conditions, GeometryBase geometry)
        => Calls.OnGeometry([geometry],
            (from edges in geometry switch {
                 Brep brep => IO.lift(() => Brepped(brep)),
                 Mesh mesh => IO.lift(() => Meshed(mesh)),
                 SubD subd => IO.lift(() => Subdivided(subd))
                     .Bind(rows => when(!rows.IsEmpty, IO.lift(() => subd.UpdateSurfaceMeshCache(lazyUpdate: true)).Map(unit)).As().Map(_ => rows)),
                 _ => Scopes.Acquired(new BrepConversion().Run(conditions, geometry).Bind(static converted => converted.Only))
                     .Bind(brep => IO.lift(() => Brepped(brep))),
             }
             from curves in Scopes.Transfer(edges.Map(static edge => Scopes.Transfer(edge.Piece, piece =>
                 when(edge.Reversed, Calls.Accepted(piece.Reverse)).As().Map(_ => piece))))
             from made in Join.Match(
                 Some: joiner => Scopes.Acquired(IO.pure(curves)).Bind(pieces => joiner.Run(conditions, pieces))
                     .Map(joined => joined with { Sources = joined.Sources.Map(inputs => inputs.Map(input => edges[input].Index).Strict()).Strict() }),
                 None: () => IO.pure(new Shapes<Curve>(curves) { Sources = edges.Map(static edge => Seq(edge.Index)).Strict() }))
             select made).Bracket());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Brepped(Brep brep) {
        static Seq<(BrepEdge Edge, bool Reversed)> Boundary(BrepLoop loop) => toSeq(loop.Trims).Choose(static trim => Optional(trim.Edge).Map(edge => (edge, trim.IsReversed())));

        return Filtered(
                brep,
                toSeq(brep.Edges),
                static edge => edge.Valence,
                index => brep.Within(ComponentIndexType.BrepFace, [index]).Map(_ => toSeq(brep.Faces[index].Loops).Bind(Boundary).Distinct(static row => row.Edge.EdgeIndex)),
                index => brep.Within(ComponentIndexType.BrepLoop, [index]).Map(_ => Boundary(brep.Loops[index])))
            .Map(static rows => rows.Map(static row => (row.Edge.EdgeIndex, row.Reversed, Calls.Of(row.Edge.DuplicateCurve))).Strict());
    }

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Meshed(Mesh mesh)
        => Filtered(
                mesh,
                toSeq(Range(0, mesh.TopologyEdges.Count)),
                edge => Adjacent(mesh.TopologyEdges.GetConnectedFaces(edge).Length),
                index => mesh.Within(ComponentIndexType.MeshFace, [index])
                    .Map(_ => toSeq(mesh.TopologyEdges.GetEdgesForFace(index, out bool[] forward)).Map((edge, at) => (Edge: edge, Reversed: !forward[at]))))
            .Map(rows => rows.Map(row => (row.Edge, row.Reversed, Calls.Of<Curve>(() => new LineCurve(mesh.TopologyEdges.EdgeLine(row.Edge))))).Strict());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Subdivided(SubD subd)
        => Filtered(
                subd,
                toSeq(subd.Edges),
                static edge => Adjacent(edge.FaceCount),
                index => subd.Within(ComponentIndexType.SubdFace, [index])
                    .Map(_ => subd.Faces.Find((uint)index))
                    .Map(static found => toSeq(Range(0, found.EdgeCount)).Map(at => (Edge: found.EdgeAt(at), Reversed: !found.EdgeDirectionMatchesFaceOrientation(at)))))
            .Map(rows => rows.Map(row => (row.Edge.ComponentIndex().Index, row.Reversed, Calls.Of<Curve>(() => row.Edge.ToNurbsCurve(ClampEnds)))).Strict());

    private Fin<Seq<(TEdge Edge, bool Reversed)>> Filtered<TEdge>(
        GeometryBase source,
        Seq<TEdge> all,
        Func<TEdge, EdgeAdjacency> valence,
        Func<int, Fin<Seq<(TEdge Edge, bool Reversed)>>> face,
        Func<int, Fin<Seq<(TEdge Edge, bool Reversed)>>>? loop = null)
        => Filter switch {
            EdgeFilter.All => all.Map(static edge => (Edge: edge, Reversed: false)),
            EdgeFilter.Valence filter => Conversions.Known(filter.Adjacency)
                .Map(adjacency => all.Filter(edge => valence(edge) == adjacency).Map(static edge => (Edge: edge, Reversed: false))),
            EdgeFilter.Face filter => face(filter.Index),
            EdgeFilter.Loop filter => loop is null ? Fault.Of(RhinoReason.Mismatched, (Filter, source.ObjectType)) : loop(filter.Index),
        };

    private static EdgeAdjacency Adjacent(int faces)
        => faces switch {
            0 => EdgeAdjacency.None,
            1 => EdgeAdjacency.Naked,
            2 => EdgeAdjacency.Interior,
            _ => EdgeAdjacency.NonManifold,
        };
}
