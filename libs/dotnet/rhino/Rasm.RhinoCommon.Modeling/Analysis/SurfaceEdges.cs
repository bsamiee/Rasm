using System.ComponentModel.DataAnnotations;
using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeKind { Arris, InnerCorner, Boundary }

public enum EdgePlace { Elsewhere, Corner, Jamb, Sill, Head, Coping, Drip }

public sealed record EdgeLine(Curve Curve, EdgeKind Kind, EdgePlace Place, Seq<(int Edge, double Turn)> Edges);

public sealed record EdgeLines(params Seq<EdgeLine> Rows) : Shapes {
    public override Seq<GeometryBase> Geometry => Rows.Map(static GeometryBase (row) => row.Curve).Strict();
}

internal readonly record struct EdgeSide(int Face, Vector3d Normal, Vector3d Into);

internal readonly record struct EdgePiece(int Edge, Interval Span, Line Chord, EdgeSide First, Option<EdgeSide> Second) {
    internal Seq<EdgeSide> Sides => First.Cons(Second.ToSeq());

    internal Seq<(int First, int Second)> Faces {
        get {
            int face = First.Face;
            return Second.ToSeq().Map(other => (int.Min(face, other.Face), int.Max(face, other.Face)));
        }
    }

    internal double Turn {
        get {
            Vector3d normal = First.Normal;
            return Second.Map(other => Vector3d.VectorAngle(normal, other.Normal)).IfNone(0d);
        }
    }

    internal EdgeKind Kind {
        get {
            Vector3d into = First.Into;
            return Second.Map(other => into * other.Normal > 0d ? EdgeKind.InnerCorner : EdgeKind.Arris).IfNone(EdgeKind.Boundary);
        }
    }
}

internal sealed record MeshFacets(Point3d[] Centers, Vector3d[] Normals, double[] Areas, Seq<EdgePiece> Edges) {
    private sealed record Seam(int Edge, Line Chord, Seq<EdgeSide> Sides);

    internal static IO<MeshFacets> Of(Tolerances tolerances, Mesh mesh)
        => from read in IO.lift(() => Read(mesh))
           from seams in Divided(tolerances, read.Normals.Length, read.Seams)
           select new MeshFacets(read.Centers, read.Normals, read.Areas, seams.Bind(seam => Paired(tolerances.Angle, seam.Sides)
               .Map(pair => new EdgePiece(seam.Edge, default, seam.Chord, pair.First, pair.Second))).Strict());

    private static (Point3d[] Centers, Vector3d[] Normals, double[] Areas, Seq<Seam> Seams) Read(Mesh mesh) {
        double outward = mesh.SolidOrientation() < 0 ? -1d : 1d;
        Point3d[] points = mesh.Vertices.ToPoint3dArray();
        Point3d[] centers = [.. Enumerable.Range(0, mesh.Faces.Count).Select(mesh.Faces.GetFaceCenter)];
        Vector3d[] areas = [.. mesh.Faces.Select(face => outward * Vector3d.CrossProduct(points[face.C] - points[face.A], points[face.D] - points[face.B]) / 2d)];
        Vector3d[] normals = [.. areas.Select(static area => area.Unitize() ? area : Vector3d.Zero)];

        EdgeSide Side(int face, Line chord) {
            Vector3d reach = centers[face] - chord.PointAt(0.5d);
            Vector3d into = reach - reach * chord.UnitTangent * chord.UnitTangent;
            return new(face, normals[face], into.Unitize() ? into : Vector3d.Zero);
        }

        return (centers, normals, [.. areas.Select(static area => area.Length)], toSeq(Enumerable.Range(0, mesh.TopologyEdges.Count)
            .Select(edge => (Edge: edge, Chord: mesh.TopologyEdges.EdgeLine(edge)))
            .Select(row => new Seam(row.Edge, row.Chord, toSeq(mesh.TopologyEdges.GetConnectedFaces(row.Edge).Distinct().Select(face => Side(face, row.Chord))).Strict()))).Strict());
    }

    // --- [CONTACTS]

    private static IO<Seq<Seam>> Divided(Tolerances tolerances, int faces, Seq<Seam> seams) {
        ForestDisjointSet<int> bodies = TopologyGraph.Partition(Enumerable.Range(0, faces),
            seams.Filter(static seam => seam.Sides.Count is 2).Map(static seam => (seam.Sides[0].Face, seam.Sides[1].Face)));
        bool several = bodies.SetCount > 1;
        ILookup<bool, Seam> split = seams.ToLookup(seam => seam.Sides.Count is not 2 || (several && Vector3d.VectorAngle(seam.Sides[0].Normal, seam.Sides[1].Normal) > tolerances.Angle));
        Seq<Seam> loose = toSeq(split[true]).Strict();
        return Search.Overlaps(loose.Map(static seam => seam.Chord.BoundingBox).Strict(), tolerances.Absolute).Map(pairs => {
            ForestDisjointSet<int> lines = TopologyGraph.Partition(Enumerable.Range(0, loose.Count),
                pairs.Filter(pair => pair.First != pair.Second && Overlaps(tolerances.Absolute, loose[pair.First].Chord, loose[pair.Second].Chord)));
            return toSeq(split[false]).Strict() + toSeq(loose.Map(static (seam, index) => (Seam: seam, Index: index)).GroupBy(row => lines.FindSet(row.Index), static row => row.Seam))
                .Bind(group => toSeq(group).Strict() switch {
                    [var alone] => Seq(alone),
                    var along => Shared(tolerances.Absolute, along),
                }).Strict();
        });
    }

    private static bool Overlaps(double tolerance, Line first, Line second) {
        (Line line, Line other) = first.Length >= second.Length ? (first, second) : (second, first);
        (double low, double high) = Within(line, other);
        return line.DistanceTo(other.From, limitToFiniteSegment: false) <= tolerance && line.DistanceTo(other.To, limitToFiniteSegment: false) <= tolerance
            && (double.Min(high, 1d) - double.Max(low, 0d)) * line.Length > tolerance;
    }

    private static (double Low, double High) Within(Line line, Line other) {
        (double from, double to) = (line.ClosestParameter(other.From), line.ClosestParameter(other.To));
        return (double.Min(from, to), double.Max(from, to));
    }

    private static Seq<Seam> Shared(double tolerance, Seq<Seam> along) {
        Line line = along.Map(static seam => seam.Chord).MaxBy(static chord => chord.Length);
        Seq<(Seam Seam, double Low, double High)> spans = along.Map(seam => {
            (double low, double high) = Within(line, seam.Chord);
            return (seam, low, high);
        }).Strict();
        Seq<double> stops = toSeq(spans.Bind(static span => Seq(span.Low, span.High)).Order()).Strict();
        return stops.Zip(stops.Tail).Filter(part => (part.Second - part.First) * line.Length > tolerance).Bind(part => {
            double middle = (part.First + part.Second) / 2d;
            Seq<Seam> covering = spans.Filter(span => span.Low < middle && middle < span.High).Map(static span => span.Seam).Strict();
            return covering.Head.ToSeq().Map(first => new Seam(first.Edge, new Line(line.PointAt(part.First), line.PointAt(part.Second)), covering.Bind(static seam => seam.Sides).Strict()));
        }).Strict();
    }

    private static Seq<(EdgeSide First, Option<EdgeSide> Second)> Paired(double angle, Seq<EdgeSide> sides) {
        double Open(int from, int to) => double.Atan2(sides[to].Into * sides[from].Normal, sides[to].Into * sides[from].Into) switch {
            var turn when turn < -angle => turn + double.Tau,
            var turn => double.Max(turn, 0d),
        };

        int Facing(int from) => Enumerable.Range(0, sides.Count).Where(to => to != from).MinBy(to => Open(from, to));

        return sides switch {
            [] => [],
            [var only] => [(only, None)],
            [var first, var second] => [(first, Some(second))],
            _ => toSeq(Enumerable.Range(0, sides.Count).Select(from => (From: from, To: Facing(from)))
                .Where(pair => pair.From < pair.To && Facing(pair.To) == pair.From && Open(pair.From, pair.To) > angle)
                .Select(pair => (sides[pair.From], Some(sides[pair.To])))).Strict(),
        };
    }
}

public sealed record SurfaceEdges : IOperation<GeometryBase, EdgeLines> {
    private static readonly double s_slope = double.Sqrt(0.5d);

    public Vector3d Up { get; init; } = Vector3d.ZAxis;

    [Range(0d, double.Pi)]
    public double Crease { get; init; } = double.Pi / 6d;

    public bool Join { get; init; } = true;

    public IO<EdgeLines> Run(Conditions conditions, GeometryBase subject)
        => IO.lift(() => Axis).Bind(up => Operations.Detached(Seq(subject), held => held[0] switch {
            Mesh mesh => MeshFacets.Of(conditions.Tolerances, mesh).Bind(facets => Drawn(conditions, Placed(conditions.Tolerances, up, facets.Normals.Length, facets.Edges),
                static (first, _) => Calls.Of<Curve>(() => new LineCurve(first.Chord)))),
            var solid => BrepConversion.Scoped(solid).Bind(brep => IO.lift(() => Divided(conditions.Tolerances, brep))
                .Bind(pieces => Drawn(conditions, Placed(conditions.Tolerances, up, brep.Faces.Count, pieces), (first, last) => Calls.Of(() => {
                    BrepEdge edge = brep.Edges[first.Edge];
                    Interval span = new(first.Span.T0, last.Span.T1);
                    return span == edge.Domain ? edge.DuplicateCurve() : edge.Trim(span);
                })))).Bracket(),
        }));

    private IO<EdgeLines> Drawn(Conditions conditions, Seq<(EdgePiece Piece, Option<EdgePlace> Place)> placed, Func<EdgePiece, EdgePiece, IO<Curve>> curve) {
        Seq<(EdgePiece First, EdgePiece Last, EdgePlace Place, double Turn)> runs = toSeq(placed.Index()
            .GroupAdjacent(static row => (row.Item.Piece.Edge, row.Item.Piece.Kind, row.Item.Place, Alone: row.Item.Piece.Span.IsSingleton ? row.Index : -1),
                static (key, rows) => key.Place.Map(place => (rows[0].Item.Piece, rows[^1].Item.Piece, place, rows.Max(static row => row.Item.Piece.Turn))))).Somes().Strict();
        return Scopes.Transfer(toSeq(runs.Index().GroupBy(row => (row.Item.First.Kind, row.Item.Place, Alone: Join ? -1 : row.Index), static row => row.Item)).Map(group => {
        Seq<(EdgePiece First, EdgePiece Last, EdgePlace Place, double Turn)> members = toSeq(group).Strict();
        return (from pieces in Scopes.Acquired(Scopes.Transfer(members.Map(run => curve(run.First, run.Last))))
                from joined in new CurveCombination.Joined().Run(conditions, pieces)
                select new EdgeLines(joined.Values.Zip(joined.Sources).Map(row => new EdgeLine(row.First, group.Key.Kind, group.Key.Place,
                        row.Second.Map(input => (members[input].First.Edge, members[input].Turn)).Strict())).Strict())).Bracket();
    })).Map(static groups => new EdgeLines(groups.Bind(static group => group.Rows).Strict()));
    }

    // --- [PLACES]

    internal Fin<Vector3d> Axis {
        get {
            Vector3d axis = Up;
            return from upright in Fault.Unless(axis.Unitize(), RhinoReason.Invalid, Up)
                   from valid in Fault.Unless(Crease is >= 0d and < double.Pi, RhinoReason.OutOfRange, Crease)
                   select axis;
        }
    }

    internal static bool IsPlumb(Vector3d direction, Vector3d up) => double.Abs(direction * up) > s_slope;

    internal Seq<(EdgePiece Piece, Option<EdgePlace> Place)> Placed(Tolerances tolerances, Vector3d up, int faces, Seq<EdgePiece> pieces) {
        Seq<(EdgePiece Piece, bool Sharp)> told = pieces.Filter(static piece => piece.Second.IsSome || !piece.First.Normal.IsZero)
            .Map(piece => (piece, piece.Second.IsNone || piece.Turn > Crease)).Strict();
        ForestDisjointSet<int> smooth = TopologyGraph.Partition(Enumerable.Range(0, faces), told.Filter(static row => !row.Sharp).SelectMany(static row => row.Piece.Faces));
        ILookup<int, Line> rims = told.Filter(static row => row.Sharp).Map(static row => row.Piece).SelectMany(piece => piece.Sides.Map(side => (Patch: smooth.FindSet(side.Face), piece.Chord))).ToLookup(static row => row.Patch, static row => row.Chord);

        bool Opens(EdgePiece piece, EdgeSide side) {
            Point3d beside = piece.Chord.PointAt(0.5d) - side.Into * (10d * tolerances.Absolute);
            Vector3d across = Vector3d.CrossProduct(up, side.Normal);
            double[] reaches = [.. rims[smooth.FindSet(side.Face)]
                .Select(rim => (Rim: rim, From: (rim.From - beside) * up, To: (rim.To - beside) * up))
                .Where(static row => row.From < 0d != row.To < 0d)
                .Select(row => (row.Rim.PointAt(row.From / (row.From - row.To)) - beside) * across)];
            return reaches.Any(static reach => reach < 0d) && reaches.Any(static reach => reach > 0d);
        }

        EdgePlace Place(EdgePiece piece) {
            Seq<EdgeSide> upright = piece.Sides.Filter(side => !IsPlumb(side.Normal, up)).Strict();
            return (piece.Kind, Plumb: IsPlumb(piece.Chord.UnitTangent, up), upright) switch {
                (EdgeKind.InnerCorner, _, _) or (_, _, []) => EdgePlace.Elsewhere,
                (_, true, _) when upright.Count == piece.Sides.Count => upright.Exists(side => Opens(piece, side)) ? EdgePlace.Jamb : EdgePlace.Corner,
                (_, false, [var only]) => (Below: only.Into * up > 0d, Opens: Opens(piece, only)) switch {
                    (true, true) => EdgePlace.Head,
                    (true, false) => EdgePlace.Drip,
                    (false, true) => EdgePlace.Sill,
                    (false, false) => EdgePlace.Coping,
                },
                _ => EdgePlace.Elsewhere,
            };
        }

        return told.Map(row => (row.Piece, Conversions.Present(row.Sharp, row.Piece).Map(Place))).Strict();
    }

    // --- [SOLIDS]

    private static Fin<Seq<EdgePiece>> Divided(Tolerances tolerances, Brep brep) {
        double outward = brep.SolidOrientation is BrepSolidOrientation.Inward ? -1d : 1d;
        return Calls.Each(toSeq(brep.Edges).Filter(static edge => edge.Valence is EdgeAdjacency.Naked or EdgeAdjacency.Interior), (edge, _) =>
                from stops in Stops(tolerances, edge)
                from pieces in Calls.Each(stops.Zip(stops.Tail), (span, _) => Sides(edge, (span.First + span.Second) / 2d, outward).Map(sides => sides.Head.Map(first =>
                    new EdgePiece(edge.EdgeIndex, new Interval(span.First, span.Second), new Line(edge.PointAt(span.First), edge.PointAt(span.Second)), first, sides.Tail.Head))))
                select pieces.Somes())
            .Map(static rows => rows.Flatten().Strict());
    }

    private static Fin<Seq<double>> Stops(Tolerances tolerances, BrepEdge edge) {
        using PolylineCurve? chords = edge.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d);
        return from drawn in Conversions.Required(chords, subject: edge.EdgeIndex)
               from stops in Conversions.Required(edge.DivideByCount(drawn.PointCount - 1, includeEnds: true), subject: edge.EdgeIndex)
               select toSeq(stops).Filter(stop => stop < edge.Domain.T1).Add(edge.Domain.T1).Strict();
    }

    private static Fin<Seq<EdgeSide>> Sides(BrepEdge edge, double middle, double outward)
        => from inward in Fault.Unless(edge.Get3dVectorsIntoFaces(middle, out Vector3d[] vectors, out _), RhinoReason.Declined, edge.EdgeIndex).Map(_ => vectors)
           from sides in Calls.Each(toSeq(edge.TrimIndices()), (index, at) => {
               BrepTrim trim = edge.Brep.Trims[index];
               return Fault.Unless(trim.GetTrimParameter(middle, out double parameter), RhinoReason.Declined, edge.EdgeIndex, at).Map(_ => {
                   Point3d uv = trim.PointAt(parameter);
                   return new EdgeSide(trim.Face.FaceIndex, outward * trim.Face.OrientedNormalAt(uv.X, uv.Y), inward[at]);
               });
           })
           select sides;
}
