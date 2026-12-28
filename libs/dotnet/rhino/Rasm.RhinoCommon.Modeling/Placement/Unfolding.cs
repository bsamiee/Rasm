using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnfoldedMesh(Mesh Source, Mesh Flat, Seq<Plane> Frames, Seq<int> Pieces, Seq<int> Seams, double Unit) : Shapes {
    internal Seq<int> Layers { get; init; }

    public override Seq<GeometryBase> Geometry => [Flat];

    public Point2d At(int face, Point3d point) => On(Frames[face], point) / Unit;

    internal static Point2d On(Plane frame, Point3d point) => frame.ClosestParameter(point, out double along, out double up) ? new Point2d(along, up) : Point2d.Unset;

    // --- [SURFACES]

    public IO<Seq<Seq<Point3d>>> PointsAt(Conditions conditions, Seq<Point2d> sheet)
        => Operations.Detached(Seq(Source), held => Stacked(conditions, held[0]).Bind(stack => IO.lift(() => sheet.Map(at =>
            toSeq(Intersection.MeshLine(stack.Mesh, new Line(new Point3d(at.X, at.Y, -stack.Gap), new Point3d(at.X, at.Y, stack.Gap * (1d + Layers.Max(0)))))
                .DistinctBy(point => double.Round(point.Z / stack.Gap))).Choose(point => Lifted(held[0], stack.Mesh, point, stack.Gap)).Strict()).Strict())).Bracket());

    public IO<Shapes<Curve>> Curves(Conditions conditions, Seq<Curve> sheet)
        => Operations.Detached(Seq(Source), held =>
            (from tolerances in IO.lift(Tolerances.Validated(conditions.Tolerances.Absolute / Unit, conditions.Tolerances.Relative, conditions.Tolerances.Angle))
             from stack in Stacked(conditions, held[0])
             from cut in Scopes.Acquired(new Projection(Seq(stack.Mesh)) { Along = Vector3d.ZAxis }.Run(tolerances, sheet))
             from lines in IO.lift(() => Calls.Each(cut.Values, (curve, index) =>
                 Fault.Unless(curve.TryGetPolyline(out Polyline line), RhinoReason.Mismatched, curve.ObjectType, index).Bind(_ => Calls.Each(toSeq(line), (point, _) =>
                     Lifted(held[0], stack.Mesh, point, stack.Gap).ToFin(Fault.Of(RhinoReason.Missing, point, index))))))
             let drawn = cut.Sources.Zip(lines).ToLookup(static row => row.First[0], static row => row.Second)
             from laid in Scopes.Transfer(sheet.Map((_, index) =>
                 (from pieces in Scopes.Acquired(Calls.Many<Curve>(() => drawn[index].Select(static points => new PolylineCurve(points)), minimum: 0))
                  from joined in new CurveCombination.Joined().Run(conditions, pieces)
                  select joined).Bracket()))
             select Shapes<Curve>.Sourced(laid.Map(static joined => joined.Values), static curves => new Shapes<Curve>(curves))).Bracket());

    private IO<(Mesh Mesh, double Gap)> Stacked(Conditions conditions, Mesh source) {
        double gap = 100d * conditions.Tolerances.Absolute / Unit;
        return from stacked in Scopes.Acquired(Calls.Of(() => Sheet(source, Frames, Unit, face => Layers[face] * gap)))
               from welded in IO.lift(() => stacked.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true))
               select (stacked, gap);
    }

    private static Option<Point3d> Lifted(Mesh source, Mesh stacked, Point3d point, double gap)
        => Optional(stacked.ClosestMeshPoint(point, gap / 2d)).Map(found => source.PointAt(found.FaceIndex, found.T[0], found.T[1], found.T[2], found.T[3]));

    internal static Mesh Sheet(Mesh source, Seq<Plane> frames, double unit, Func<int, double> height) {
        Mesh flat = new();
        flat.Vertices.UseDoublePrecisionVertices = true;
        source.Faces.ForEach((face, index) => {
            int[] corners = [.. Enumerable.Range(0, face.IsTriangle ? 3 : 4)
                .Select(at => On(frames[index], source.Vertices.Point3dAt(face[at])) / unit)
                .Select(at => flat.Vertices.Add(at.X, at.Y, height(index)))];
            _ = flat.Faces.AddFace(corners[0], corners[1], corners[2], corners[^1]);
        });
        return flat;
    }
}

public sealed record Unfolding : IOperation<Mesh, UnfoldedMesh> {
    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    public Option<Point3d> Origin { get; init; }

    [Range(0d, double.Pi)]
    public double Crease { get; init; } = double.Pi / 6d;

    public bool RoundCorners { get; init; } = true;

    [Range(double.Epsilon, double.MaxValue)]
    public double Unit { get; init; } = 1d;

    public IO<UnfoldedMesh> Run(Conditions conditions, Mesh mesh)
        => Operations.Detached(Seq(mesh), held =>
            from up in IO.lift(() => new SurfaceEdges { Up = Up, Crease = Crease }.Axis)
            from sized in IO.lift(Fault.Unless(Unit is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Unit))
            from present in IO.lift(() => Fault.Unless(held[0].Faces.Count > 0, RhinoReason.Missing, nameof(Mesh.Faces)))
            from token in cancelToken
            from unfolded in IO.lift(() => Unfolded(conditions.Tolerances, MeshFacets.Of(held[0]), Origin.IfNone(() => held[0].GetBoundingBox(accurate: true).Min), up, token))
            from framed in IO.lift(Calls.Each(unfolded.Frames, static (frame, index) => Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame, index)))
            from flat in Calls.Of(() => UnfoldedMesh.Sheet(held[0], unfolded.Frames, Unit, static _ => 0d))
            select new UnfoldedMesh(mesh, flat, unfolded.Frames, unfolded.Pieces, unfolded.Seams, Unit) { Layers = unfolded.Layers });

    // --- [FOLDS]

    private (Seq<Plane> Frames, Seq<int> Pieces, Seq<int> Layers, Seq<int> Seams) Unfolded(Tolerances tolerances, MeshFacets facets, Point3d origin, Vector3d up, CancellationToken token) {
        int[] faces = [.. Enumerable.Range(0, facets.Normals.Length)];
        FrozenDictionary<int, EdgePlace> sharp = new SurfaceEdges { Crease = Crease }.Placed(tolerances, up, faces.Length, facets.Edges)
            .ToFrozenDictionary(static row => row.Piece.Edge, static row => row.Place);
        static Seq<(int First, int Second)> Across(EdgePiece piece) {
            int face = piece.First.Face;
            return piece.Second.ToSeq().Map(other => (int.Min(face, other.Face), int.Max(face, other.Face)));
        }

        (bool Upright, double Area) Standing(int face) => (!SurfaceEdges.IsPlumb(facets.Normals[face], up), facets.Areas[face]);
        Point3d start = Origin.IfNone(() => facets.Centers[faces.MaxBy(Standing)]);

        Seq<EdgePiece> shared = facets.Edges.Filter(static piece => piece.Second.IsSome).Strict();
        ForestDisjointSet<int> patches = TopologyGraph.Partition(faces, shared.Filter(piece => !sharp.ContainsKey(piece.Edge)).SelectMany(Across));
        (int First, int Second) Between(EdgePiece piece) => Across(piece).Map(pair => (patches.FindSet(pair.First), patches.FindSet(pair.Second)))
            .Map(static pair => (int.Min(pair.Item1, pair.Item2), int.Max(pair.Item1, pair.Item2)))[0];
        FrozenDictionary<(int First, int Second), double> contacts = shared.GroupBy(Between, static piece => piece.Chord.Length)
            .ToFrozenDictionary(static pair => pair.Key, static pair => pair.Sum());

        (int Order, double Share) Preferred(EdgePiece piece) => sharp.TryGetValue(piece.Edge, out EdgePlace place) switch {
            false => (0, piece.Chord.Length),
            true when !SurfaceEdges.IsPlumb(piece.Chord.UnitTangent, up) => (3, contacts[Between(piece)]),
            true => (place is EdgePlace.Jamb ? 2 : 1, 0d),
        };

        STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>[] folds = [.. shared.Map(piece => (Piece: piece, Preferred: Preferred(piece)))
            .OrderBy(static row => row.Preferred.Order)
            .ThenByDescending(row => double.Round(row.Preferred.Share / tolerances.Absolute))
            .ThenBy(row => row.Piece.Chord.PointAt(0.5d).DistanceToSquared(start))
            .SelectMany((row, rank) => Across(row.Piece).Map(pair => new STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>(pair.First, pair.Second, (row.Piece, rank))))];

        bool Folds(STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)> fold) => RoundCorners || !sharp.ContainsKey(fold.Tag.Piece.Edge);

        STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>[] forest = [.. folds.Where(Folds)
            .ToUndirectedGraph<int, STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>>()
            .MinimumSpanningTreeKruskal(static fold => fold.Tag.Rank)];
        ILookup<int, (int To, Line Along)> tree = forest
            .SelectMany(static fold => Seq((From: fold.Source, To: fold.Target, fold.Tag.Piece.Chord), (From: fold.Target, To: fold.Source, fold.Tag.Piece.Chord)))
            .ToLookup(static step => step.From, static step => (step.To, step.Chord));

        Plane Rooted(int face) {
            Plane plane = new(facets.Centers[face], facets.Normals[face]);
            Vector3d right = Vector3d.CrossProduct(up, facets.Normals[face]);
            Plane upright = right.Length > RhinoMath.SqrtEpsilon ? new Plane(plane.Origin, right, Vector3d.CrossProduct(facets.Normals[face], right)) : plane;
            return upright with { Origin = upright.ClosestPoint(origin) };
        }

        Plane Turned(Plane frame, Line edge, int face) {
            Vector3d normal = facets.Normals[face];
            return normal.IsZero ? frame
                : frame.Rotate(double.Atan2(Vector3d.CrossProduct(frame.ZAxis, normal) * edge.UnitTangent, frame.ZAxis * normal), edge.UnitTangent, edge.From) ? frame
                : Plane.Unset;
        }

        ForestDisjointSet<int> Joined(IEnumerable<STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>> through)
            => TopologyGraph.Partition(faces, through.Select(static fold => (fold.Source, fold.Target)));

        Seq<int> Numbered(ForestDisjointSet<int> sets) {
            int[] roots = [.. faces.Select(sets.FindSet)];
            FrozenDictionary<int, int> numbers = roots.Distinct().Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
            return toSeq(roots.Select(root => numbers[root])).Strict();
        }

        Plane[] frames = faces.GroupBy(Joined(forest).FindSet)
            .Select(piece => piece.MaxBy(Standing))
            .SelectMany(root => SuperEnumerable.TraverseDepthFirst((Face: root, Parent: -1, Frame: Rooted(root)), node => {
                token.ThrowIfCancellationRequested();
                return tree[node.Face].Where(next => next.To != node.Parent).Select(next => (Face: next.To, Parent: node.Face, Frame: Turned(node.Frame, next.Along, next.To)));
            }))
            .ToArrayByIndex(faces.Length, static node => node.Face, static node => node.Frame);

        bool Meets(STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)> fold)
            => Folds(fold) && Seq(fold.Tag.Piece.Chord.From, fold.Tag.Piece.Chord.To)
                .ForAll(point => UnfoldedMesh.On(frames[fold.Source], point).DistanceTo(UnfoldedMesh.On(frames[fold.Target], point)) <= tolerances.Absolute);

        ILookup<bool, STaggedUndirectedEdge<int, (EdgePiece Piece, int Rank)>> held = folds.ToLookup(Meets);
        return (toSeq(frames).Strict(),
            Numbered(Joined(held[true])),
            Numbered(Joined(held[true].Where(fold => !sharp.ContainsKey(fold.Tag.Piece.Edge)))),
            toSeq(held[false].Select(static fold => fold.Tag.Piece.Edge)).Strict());
    }
}
