using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.SubDs;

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
        => Products.OnGeometry([geometry],
            (from source in geometry switch {
                 Brep or Mesh or SubD => IO.pure(geometry),
                 _ => Products.Acquired(new BrepConversion().Run(conditions, geometry).Bind(static converted => converted.Only)).Map(static GeometryBase (brep) => brep),
             }
             from edges in IO.lift(() => source switch {
                 Brep brep => Brepped(brep),
                 Mesh mesh => Meshed(mesh),
                 SubD subd => Subdivided(subd),
                 _ => Fin.Fail<Seq<(int Index, bool Reversed, IO<Curve> Piece)>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
             })
             from curves in Products.Transfer(edges.Map(static edge => Products.Transfer(edge.Piece, piece =>
                 when(edge.Reversed, Products.Accepted(piece.Reverse)).As().Map(_ => piece))))
             from made in Join.Match(
                 Some: joiner => Products.Acquired(IO.pure(curves)).Bind(pieces => joiner.Run(conditions, pieces))
                     .Map(joined => joined with { Sources = joined.Sources.Map(inputs => inputs.Map(input => edges[input].Index).Strict()).Strict() }),
                 None: () => IO.pure(new Shapes<Curve>(curves) { Sources = edges.Map(static edge => Seq(edge.Index)).Strict() }))
             select made).Bracket());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Brepped(Brep brep) {
        static Seq<(BrepEdge Edge, bool Reversed)> Boundary(BrepLoop loop)
            => toSeq(loop.Trims).Choose(static trim => Optional(trim.Edge).Map(edge => (edge, trim.IsReversed())));

        return (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(brep.Edges).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Valence filter => Fin.Succ(toSeq(brep.Edges).Filter(edge => edge.Valence == filter.Adjacency).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Face face => brep.Within(ComponentIndexType.BrepFace, [face.Index])
                    .Map(_ => toSeq(brep.Faces[face.Index].Loops).Bind(Boundary).Distinct(static row => row.Edge.EdgeIndex)),
                EdgeFilter.Loop loop => brep.Within(ComponentIndexType.BrepLoop, [loop.Index]).Map(_ => Boundary(brep.Loops[loop.Index])),
            })
            .Map(static rows => rows.Map(static row => (row.Edge.EdgeIndex, row.Reversed, Products.Of(row.Edge.DuplicateCurve))).Strict());
    }

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Meshed(Mesh mesh)
        => (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(Range(0, mesh.TopologyEdges.Count)).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Valence filter => Fin.Succ(toSeq(Range(0, mesh.TopologyEdges.Count))
                    .Filter(edge => Adjacent(mesh.TopologyEdges.GetConnectedFaces(edge).Length) == filter.Adjacency).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Face face => mesh.Within(ComponentIndexType.MeshFace, [face.Index])
                    .Map(_ => toSeq(mesh.TopologyEdges.GetEdgesForFace(face.Index, out bool[] forward)).Map((edge, at) => (Edge: edge, Reversed: !forward[at]))),
                EdgeFilter.Loop => Fault.Of(RhinoReason.Mismatched, (Filter, mesh.ObjectType)),
            })
            .Map(rows => rows.Map(row => (row.Edge, row.Reversed, Products.Of<Curve>(() => new LineCurve(mesh.TopologyEdges.EdgeLine(row.Edge))))).Strict());

    private Fin<Seq<(int Index, bool Reversed, IO<Curve> Piece)>> Subdivided(SubD subd)
        => (Filter switch {
                EdgeFilter.All => Fin.Succ(toSeq(subd.Edges).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Valence filter => Fin.Succ(toSeq(subd.Edges).Filter(edge => Adjacent(edge.FaceCount) == filter.Adjacency).Map(static edge => (Edge: edge, Reversed: false))),
                EdgeFilter.Face face => subd.Within(ComponentIndexType.SubdFace, [face.Index])
                    .Map(_ => subd.Faces.Find((uint)face.Index))
                    .Map(static found => toSeq(Range(0, found.EdgeCount)).Map(at => (Edge: found.EdgeAt(at), Reversed: !found.EdgeDirectionMatchesFaceOrientation(at)))),
                EdgeFilter.Loop => Fault.Of(RhinoReason.Mismatched, (Filter, subd.ObjectType)),
            })
            .Map(rows => {
                _ = subd.UpdateSurfaceMeshCache(lazyUpdate: true);
                return rows.Map(row => (row.Edge.ComponentIndex().Index, row.Reversed, Products.Of<Curve>(() => row.Edge.ToNurbsCurve(ClampEnds)))).Strict();
            });

    private static EdgeAdjacency Adjacent(int faces)
        => faces switch {
            0 => EdgeAdjacency.None,
            1 => EdgeAdjacency.Naked,
            2 => EdgeAdjacency.Interior,
            _ => EdgeAdjacency.NonManifold,
        };
}
