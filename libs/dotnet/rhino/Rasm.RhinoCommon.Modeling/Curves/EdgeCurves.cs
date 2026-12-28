using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeCurves : IOperation<GeometryBase, Shapes<Curve>> {
    public Option<EdgeAdjacency> Valence { get; init; }

    public Option<ComponentIndex> Around { get; init; }

    public Option<CurveCombination.Joined> Join { get; init; }

    public bool ClampEnds { get; init; } = true;

    public IO<Shapes<Curve>> Run(Conditions conditions, GeometryBase geometry)
        => Calls.OnGeometry([geometry],
            (from edges in geometry switch {
                Mesh mesh => IO.lift(() => Meshed(mesh)),
                SubD subd => IO.lift(() => Subdivided(subd))
                    .Bind(rows => when(!rows.IsEmpty, IO.lift(() => subd.UpdateSurfaceMeshCache(lazyUpdate: true)).Map(unit)).As().Map(_ => rows)),
                _ => BrepConversion.Scoped(geometry).Bind(brep => IO.lift(() => Brepped(brep))),
            }
             let curves = Scopes.Transfer(edges.Map(static edge => Scopes.Transfer(edge.Piece, piece =>
                 when(edge.Reversed, Calls.Accepted(piece.Reverse)).As().Map(_ => piece))))
             from made in Join.Match(
                 Some: joiner => Scopes.Acquired(curves).Bind(pieces => joiner.Run(conditions, pieces))
                     .Map(joined => joined with { Sources = joined.Sources.Map(inputs => inputs.Map(input => edges[input].Index).Strict()).Strict() }),
                 None: () => curves.Map(pieces => new Shapes<Curve>(pieces) { Sources = edges.Map(static edge => Seq(edge.Index)).Strict() }))
             select made).Bracket());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Brepped(Brep brep) {
        static Seq<(BrepEdge Edge, bool Reversed)> Boundary(BrepLoop loop) => toSeq(loop.Trims).Choose(static trim => Optional(trim.Edge).Map(edge => (edge, trim.IsReversed())));

        return Filtered(
                brep,
                toSeq(brep.Edges),
                static edge => edge.Valence,
                component => component.ComponentIndexType switch {
                    ComponentIndexType.BrepFace => Some(toSeq(brep.Faces[component.Index].Loops).Bind(Boundary).Distinct(static row => row.Edge.EdgeIndex)),
                    ComponentIndexType.BrepLoop => Some(Boundary(brep.Loops[component.Index])),
                    _ => None,
                })
            .Map(static rows => rows.Map(static row => (row.Edge.EdgeIndex, row.Reversed, Calls.Of(row.Edge.DuplicateCurve))).Strict());
    }

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Meshed(Mesh mesh)
        => Filtered(
                mesh,
                toSeq(Range(0, mesh.TopologyEdges.Count)),
                edge => Adjacent(mesh.TopologyEdges.GetConnectedFaces(edge).Length),
                component => component.ComponentIndexType is ComponentIndexType.MeshFace
                    ? Some(toSeq(mesh.TopologyEdges.GetEdgesForFace(component.Index, out bool[] forward)).Map((edge, at) => (Edge: edge, Reversed: !forward[at])))
                    : None)
            .Map(rows => rows.Map(row => (row.Edge, row.Reversed, Calls.Of<Curve>(() => new LineCurve(mesh.TopologyEdges.EdgeLine(row.Edge))))).Strict());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Subdivided(SubD subd)
        => Filtered(
                subd,
                toSeq(subd.Edges),
                static edge => Adjacent(edge.FaceCount),
                component => component.ComponentIndexType is ComponentIndexType.SubdFace && subd.Faces.Find((uint)component.Index) is { } found
                    ? Some(toSeq(Range(0, found.EdgeCount)).Map(at => (Edge: found.EdgeAt(at), Reversed: !found.EdgeDirectionMatchesFaceOrientation(at))))
                    : None)
            .Map(rows => rows.Map(row => (row.Edge.ComponentIndex().Index, row.Reversed, Calls.Of<Curve>(() => row.Edge.ToNurbsCurve(ClampEnds)))).Strict());

    private Fin<Seq<(TEdge Edge, bool Reversed)>> Filtered<TEdge>(
        GeometryBase source, Seq<TEdge> all, Func<TEdge, EdgeAdjacency> valence, Func<ComponentIndex, Option<Seq<(TEdge Edge, bool Reversed)>>> around)
        => from adjacency in Valence.Traverse(static held => Conversions.Known(held)).As()
           from edges in Around.Match(
               Some: component => source.Within([component])
                   .Bind(_ => around(component).ToFin(Fault.Of(RhinoReason.Mismatched, (component.ComponentIndexType, source.ObjectType)))),
               None: () => Fin.Succ(all.Map(static edge => (Edge: edge, Reversed: false))))
           select adjacency.Match(Some: wanted => edges.Filter(row => valence(row.Edge) == wanted).Strict(), None: () => edges);

    private static EdgeAdjacency Adjacent(int faces)
        => faces switch {
            0 => EdgeAdjacency.None,
            1 => EdgeAdjacency.Naked,
            2 => EdgeAdjacency.Interior,
            _ => EdgeAdjacency.NonManifold,
        };
}
