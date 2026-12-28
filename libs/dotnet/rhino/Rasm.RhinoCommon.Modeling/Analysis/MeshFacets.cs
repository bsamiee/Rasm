using QuikGraph.Collections;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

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
