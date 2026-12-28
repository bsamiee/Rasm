using System.ComponentModel;
using MathNet.Numerics.Interpolation;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A line through the model with a point for each share of its length, or of its time")]
public sealed class CameraRail {
    private readonly Func<double, Fin<Point3d>> _at;

    private CameraRail(double length, bool closed, Func<double, Fin<Point3d>> at, Seq<double> marks = default)
        => (Length, IsClosed, _at, Marks) = (length, closed, at, marks);

    public double Length { get; }

    public bool IsClosed { get; }

    public Seq<double> Marks { get; }

    public Fin<Point3d> At(double share) => Fault.Unless(share is >= 0d and <= 1d, RhinoReason.OutOfRange, share).Bind(_ => _at(share));

    // --- [CREATION]

    public static Fin<CameraRail> Of(Curve curve)
        => curve switch {
            ArcCurve { Arc: var arc } => Fault.Unless(arc.IsValid, RhinoReason.Invalid, arc).Map(_ =>
                new CameraRail(arc.Length, arc.IsCircle, share => arc.PointAt(arc.AngleDomain.ParameterAt(share)))),
            _ when curve.TryGetPolyline(out Polyline? line) => Linear(Distinct(toSeq(line)), timed: false),
            _ => Measured(curve),
        };

    public static Fin<CameraRail> Through(Seq<Point3d> points, bool smooth = false, bool closed = false) {
        Seq<Point3d> vertices = Distinct(closed ? points + points.Head.ToSeq() : points);
        return smooth && vertices.Distinct().Skip(2).Any()
            ? from valid in Fault.Unless(vertices.ForAll(static point => point.IsValid), RhinoReason.Invalid, vertices)
              from curve in Optional(Curve.CreateInterpolatedCurve(vertices, 3, vertices[0] == vertices[^1] ? CurveKnotStyle.ChordPeriodic : CurveKnotStyle.Chord))
                  .ToFin(Fault.Of(RhinoReason.Invalid, vertices))
              from rail in Interpolated(curve, vertices.Count)
              select rail
            : Linear(vertices, timed: false);
    }

    public static Fin<CameraRail> Recorded(Seq<Point3d> positions, bool closed = false, double tolerance = RhinoMath.ZeroTolerance)
        => closed
            ? Fault.Unless(!positions.IsEmpty && positions.ForAll(static point => point.IsValid), RhinoReason.Invalid, positions).Map(_ => {
                Point3d[] keys = positions.ToArray();
                return new CameraRail(new Polyline(positions + positions.Head.ToSeq()).Length, closed: true, Circled(keys, tolerance).IfNone(() => Cycled(keys)), Timed(keys.Length));
            })
            : Linear(positions, timed: true);

    public static Fin<CameraRail> Around(Point3d eye, Point3d pivot, Vector3d axis, double sweep)
        => from finite in Fault.Unless(double.IsFinite(sweep) && sweep is not 0d, RhinoReason.OutOfRange, sweep)
           from turn in Rotation(eye, pivot, axis)
           let center = new Line(pivot, pivot + axis).ClosestPoint(eye, limitToFiniteSegment: false)
           select new CameraRail(double.Abs(sweep) * center.DistanceTo(eye), Whole(sweep), share => turn(share * sweep) * eye);

    internal static Fin<Func<double, Transform>> Rotation(Point3d eye, Point3d pivot, Vector3d axis)
        => from radius in Conversions.Present(new Line(pivot, eye)).ToFin(Fault.Of(RhinoReason.Invalid, (eye, pivot)))
           from valid in Fault.Unless(axis.Unitize() && !Vector3d.CrossProduct(radius.UnitTangent, axis).IsTiny(), RhinoReason.Invalid, axis)
           select fun((double angle) => Transform.Rotation(angle, axis, pivot));

    internal static bool Whole(double sweep) => double.Abs(double.Ieee754Remainder(sweep, double.Tau)) <= RhinoMath.ZeroTolerance;

    private static Seq<Point3d> Distinct(Seq<Point3d> points)
        => points.Head.ToSeq() + points.Zip(points.Skip(1)).Filter(static pair => pair.First != pair.Second).Map(static pair => pair.Second);

    private static Seq<double> Timed(int count) => toSeq(Enumerable.Range(0, count)).Map(index => (double)index / count).Strict();

    private static Fin<CameraRail> Interpolated(Curve curve, int points) {
        using Curve owned = curve;
        double length = owned.GetLength();
        Seq<double> passed = toSeq(owned.SpanVector()).Map(at => at > owned.Domain.T0 ? owned.GetLength(new Interval(owned.Domain.T0, at)) / length : 0d).Strict();
        return Measured(owned, passed.Count == points ? passed : []);
    }

    private static Fin<CameraRail> Measured(Curve curve, Seq<double> marks = default) {
        double length = curve.GetLength();
        return from measured in Fault.Unless(length is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, curve.ObjectType)
               let closed = curve.IsClosed
               from archive in RhinoArchive.FromObject(curve)
               select new CameraRail(length, closed, share => archive.ToObject<Curve>().Bind(copy => {
                   using (copy)
                       return Conversions.Present(copy.PointAtNormalizedLength(share)).ToFin(Fault.Of(RhinoReason.Declined, (copy.ObjectType, share)));
               }), marks);
    }

    private static Fin<CameraRail> Linear(Seq<Point3d> points, bool timed)
        => from good in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let line = new Polyline(points)
           let distances = points.Zip(points.Skip(1)).Scan(0d, static (total, pair) => total + pair.First.DistanceTo(pair.Second)).ToArray()
           let length = distances[^1]
           from measured in Fault.Unless(double.IsFinite(length), RhinoReason.OutOfRange, length)
           let steps = int.Max(1, line.SegmentCount)
           let marks = timed || length is 0d ? toSeq(Enumerable.Range(0, line.Count)).Map(index => (double)index / steps) : toSeq(distances).Map(distance => distance / length)
           select new CameraRail(length, line.Count > 1 && line[0] == line[^1], timed || line.SegmentCount <= 1
               ? share => line.PointAt(share * line.SegmentCount)
               : share => line.PointAt(Parameter(distances, share * length)), marks.Strict());

    private static double Parameter(double[] distances, double reached)
        => System.Array.BinarySearch(distances, reached) switch {
            >= 0 and var index => index,
            var next when ~next == distances.Length => distances.Length - 1,
            var next => ~next - 1 + (reached - distances[~next - 1]) / (distances[~next] - distances[~next - 1]),
        };

    private static Option<Func<double, Fin<Point3d>>> Circled(Point3d[] points, double tolerance)
        => points switch {
            [var first, var second, var third, ..] => new Circle(first, second, third) switch {
                var ring when ring.IsValid && ring.ClosestParameter(first, out double zero)
                    && points.Select((point, index) => point.DistanceTo(ring.PointAt(zero + double.Tau * index / points.Length)))
                        .All(distance => distance <= tolerance) =>
                    Some<Func<double, Fin<Point3d>>>(share => ring.PointAt(zero + double.Tau * (share % 1d))),
                _ => None,
            },
            _ => None,
        };

    private static Func<double, Fin<Point3d>> Cycled(Point3d[] points) {
        Point3d origin = points[0];
        Interpolator Axis(Func<Vector3d, double> coordinate) => new(points.Select(point => coordinate(point - origin))) { Cyclical = true };
        Interpolator x = Axis(static offset => offset.X);
        Interpolator y = Axis(static offset => offset.Y);
        Interpolator z = Axis(static offset => offset.Z);
        return share => Position(share * points.Length);

        Point3d Position(double t) => origin + new Vector3d(x.InterpolateCatmullRom(t), y.InterpolateCatmullRom(t), z.InterpolateCatmullRom(t));
    }

    // --- [CHANGES]

    public bool IsCyclic => IsClosed || Length is 0d;

    public CameraRail Reversed() => new(Length, IsClosed, share => _at(1d - share), Marks.Rev().Map(static mark => 1d - mark).Strict());

    public Fin<CameraRail> Part(double from, double to)
        => Fault.Unless(from >= 0d && from < to && to <= 1d, RhinoReason.OutOfRange, (from, to)).Map(_ =>
            new CameraRail(Length * (to - from), closed: false, share => _at(double.Lerp(from, to, share)),
                Marks.Filter(mark => mark >= from && mark <= to).Map(mark => (mark - from) / (to - from)).Strict()));

    public CameraRail Ahead(double distance) {
        const double Probe = 1d / 1024d;
        double shift = Length is 0d ? 0d : distance / Length;
        return new CameraRail(Length, IsClosed, share => (share + shift, IsClosed) switch {
            (var reached, true) => _at(reached - double.Floor(reached)),
            ( > 1d and var reached, _) => Beyond(1d, reached - 1d),
            ( < 0d and var reached, _) => Beyond(0d, -reached),
            (var reached, _) => _at(reached),
        });

        Fin<Point3d> Beyond(double end, double past)
            => from last in _at(end)
               from near in _at(double.Abs(end - Probe))
               from leaving in Conversions.Present(new Line(near, last)).ToFin(Fault.Of(RhinoReason.Invalid, last))
               select last + past * Length * leaving.UnitTangent;
    }

    public Fin<CameraRail> Above(Seq<GeometryBase> ground, double height, double stride, double tolerance, Option<Vector3d> up = default) {
        const int Samples = 4;
        Vector3d rise = up.IfNone(Vector3d.ZAxis);
        return from valid in Fault.Unless(rise.Unitize() && double.IsFinite(height) && stride is > 0d and < double.PositiveInfinity && !ground.IsEmpty,
                   RhinoReason.OutOfRange, (height, stride, ground.Count))
               let count = (int)double.Clamp(double.Ceiling(Samples * Length / stride), Samples, ushort.MaxValue)
               let shares = MathNet.Numerics.Generate.LinearSpaced(count + 1, 0d, 1d)
               from path in toSeq(shares).Traverse(_at).As()
               from struck in Struck(ground, path.ToArray(), rise, stride, tolerance)
               let followed = Followed(struck, shares, Level(path[0]))
               from found in Fault.Unless(followed.Count > 2, RhinoReason.Missing, (ground.Count, path[0]))
               let level = CubicSpline.InterpolatePchipSorted(followed.Map(static step => step.Share).ToArray(), Averaged(followed.Map(static step => step.Level).ToArray()))
               let reach = new Interval(followed[0].Share, followed[^1].Share)
               select new CameraRail(Length, IsClosed, share => _at(share).Map(point =>
                   point + (level.Interpolate(double.Clamp(share, reach.T0, reach.T1)) + height - Level(point)) * rise), Marks);

        double Level(Point3d point) => new Vector3d(point) * rise;

        double[] Averaged(double[] levels) {
            int last = levels.Length - 1;
            return [.. levels.Select((_, index) => Enumerable.Range(index - Samples / 2, Samples + 1)
                .Average(near => levels[IsClosed ? (near % last + last) % last : int.Clamp(near, 0, last)]))];
        }
    }

    private static Fin<ILookup<int, double>> Struck(Seq<GeometryBase> ground, Point3d[] path, Vector3d up, double clearance, double tolerance) {
        Plane level = new(Point3d.Origin, up);
        double lowest = ground.Map(geometry => geometry.GetBoundingBox(level).Min.Z).Fold(double.PositiveInfinity, double.Min) - clearance;
        Point3d[] starts = System.Array.ConvertAll(path, point => point + (lowest - new Vector3d(point) * up) * up);
        Seq<Mesh> meshes = ground.Choose(static geometry => Optional(geometry as Mesh)).Strict();
        Seq<(GeometryBase Source, Option<Brep> Solid)> solids = ground.Filter(static geometry => geometry is not Mesh)
            .Map(static geometry => (geometry, Optional(Brep.TryConvertBrep(geometry)))).Strict();
        Fin<ILookup<int, double>> struck = Fault.Unless(solids.ForAll(static row => row.Solid.IsSome), RhinoReason.Unsupported, ground.Map(static geometry => geometry.ObjectType)).Map(_ =>
            ((meshes.IsEmpty ? [] : OnMeshes()) + (solids.IsEmpty ? [] : OnSolids())).ToLookup(static hit => hit.Index, static hit => hit.Level));
        _ = Calls.Disposed(solids.Filter(static row => !row.Solid.Exists(solid => ReferenceEquals(solid, row.Source))).Bind(static row => row.Solid.ToSeq()));
        return struck;

        Seq<(int Index, double Level)> OnMeshes() => Hits(Intersection.ProjectPointsToMeshesEx(meshes, starts, up, tolerance, out int[] indices), indices);

        Seq<(int Index, double Level)> OnSolids()
            => Hits(Intersection.ProjectPointsToBrepsEx(solids.Bind(static row => row.Solid.ToSeq()), starts, up, tolerance, out int[] indices), indices);

        Seq<(int Index, double Level)> Hits(Point3d[]? points, int[] indices)
            => points is null ? [] : toSeq(points.Zip(indices, (point, index) => (index, new Vector3d(point) * up))).Strict();
    }

    private static Seq<(double Share, double Level)> Followed(ILookup<int, double> struck, double[] shares, double start)
        => toSeq(shares.Index()).Fold((Level: start, Steps: Seq<(double Share, double Level)>()), (walked, sample) =>
            toSeq(struck[sample.Index].OrderBy(level => double.Abs(level - walked.Level))).Head
                .Map(level => (level, walked.Steps.Add((sample.Item, level)))).IfNone(walked)).Steps.Strict();
}
