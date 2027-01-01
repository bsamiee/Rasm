using MathNet.Numerics.Interpolation;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino;
using SuperLinq;

namespace Rasm.RhinoCommon.Display.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class CameraRail {
    private readonly Func<double, Fin<Point3d>> _at;

    public double Length { get; }
    public bool IsClosed { get; }
    public Seq<double> Marks { get; }

    private CameraRail(double length, bool closed, Func<double, Fin<Point3d>> at, Seq<double> marks = default)
        => (Length, IsClosed, _at, Marks) = (length, closed, at, marks);

    public bool IsCyclic => IsClosed || Length is 0d;

    public Fin<Point3d> At(double share) => Fault.Unless(share is >= 0d and <= 1d, RhinoReason.OutOfRange, share).Bind(_ => _at(share));

    // --- [CREATION]

    public static Fin<CameraRail> Of(Curve curve)
        => curve switch {
            ArcCurve { Arc: var arc } => Fault.Unless(arc.IsValid, RhinoReason.Invalid, arc).Map(_ =>
                new CameraRail(arc.Length, arc.IsCircle, share => arc.PointAt(arc.AngleDomain.ParameterAt(share)))),
            _ when curve.TryGetPolyline(out Polyline? line) => Linear(toSeq(line.DistinctUntilChanged()), timed: false),
            _ => Measured(curve, curve.GetLength()),
        };

    public static Fin<CameraRail> Through(Seq<Point3d> points, bool smooth = false, bool closed = false) {
        Seq<Point3d> vertices = toSeq((closed ? points + points.Head.ToSeq() : points).DistinctUntilChanged());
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
                Point3d[] keys = [.. positions];
                return new CameraRail(new Polyline(positions + positions.Head.ToSeq()).Length, closed: true, Circled(keys, tolerance).IfNone(() => Cycled(keys)),
                    positions.Map((_, index) => (double)index / keys.Length).Strict());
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

    private static Fin<CameraRail> Interpolated(Curve curve, int points) {
        using Curve owned = curve;
        double length = owned.GetLength();
        double start = owned.Domain.T0;
        double[] spans = owned.SpanVector();
        return Measured(owned, length, spans.Length == points
            ? toSeq(spans).Map(at => at > start ? owned.GetLength(new Interval(start, at)) / length : 0d).Strict() : []);
    }

    private static Fin<CameraRail> Measured(Curve curve, double length, Seq<double> marks = default)
        => from measured in Fault.Unless(length is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, curve.ObjectType)
           from archive in RhinoArchive.FromObject(curve)
           select new CameraRail(length, curve.IsClosed, share => archive.ToObject<Curve>().Bind(copy => {
               using (copy)
                   return Conversions.Present(copy.PointAtNormalizedLength(share)).ToFin(Fault.Of(RhinoReason.Declined, (copy.ObjectType, share)));
           }), marks);

    private static Fin<CameraRail> Linear(Seq<Point3d> points, bool timed)
        => from good in Fault.Unless(!points.IsEmpty && points.ForAll(static point => point.IsValid), RhinoReason.Invalid, points)
           let line = new Polyline(points)
           let distances = points.Zip(points.Skip(1)).Scan(0d, static (total, pair) => total + pair.First.DistanceTo(pair.Second)).ToArray()
           let length = distances[^1]
           from measured in Fault.Unless(double.IsFinite(length), RhinoReason.OutOfRange, length)
           let marks = timed || length is 0d ? points.Map((_, index) => (double)index / int.Max(1, line.SegmentCount)) : toSeq(distances).Map(distance => distance / length)
           let spline = timed || line.SegmentCount <= 1 ? null : LinearSpline.InterpolateSorted(distances, MathNet.Numerics.Generate.LinearSpaced(line.Count, 0d, line.SegmentCount))
           select new CameraRail(length, line.Count > 1 && line[0] == line[^1],
               share => line.PointAt(spline?.Interpolate(share * length) ?? share * line.SegmentCount), marks.Strict());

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
        return from valid in Fault.Unless(rise.Unitize() && double.IsFinite(height) && stride is > 0d and < double.PositiveInfinity
                   && tolerance is > 0d and < double.PositiveInfinity && !ground.IsEmpty, RhinoReason.OutOfRange, (height, stride, tolerance, ground.Count))
               let count = (int)double.Clamp(double.Ceiling(Samples * Length / stride), Samples, ushort.MaxValue)
               let shares = MathNet.Numerics.Generate.LinearSpaced(count + 1, 0d, 1d)
               from path in toSeq(shares).Traverse(_at).As()
               from struck in Struck(ground, path, rise, stride, tolerance)
               let followed = Followed(struck, shares, Level(path[0]))
               from found in Fault.Unless(followed.Count > 2, RhinoReason.Missing, (ground.Count, path[0]))
               let level = CubicSpline.InterpolatePchipSorted([.. followed.Map(static step => step.Share)], Averaged([.. followed.Map(static step => step.Level)]))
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

    private static Fin<ILookup<int, double>> Struck(Seq<GeometryBase> ground, Seq<Point3d> path, Vector3d up, double clearance, double tolerance) {
        Seq<Fin<GeometryBase>> targets = ground.Map(Target).Strict();
        Fin<ILookup<int, double>> projected = targets.Traverse(identity).As().Bind(Project);
        Fin<Unit> released = Try.lift(() => Calls.Disposed(ground.Zip(targets).Choose(static pair => pair.Second.ToOption().Filter(shape => !ReferenceEquals(shape, pair.First))))).Run();
        return (projected, released).Apply(static (hits, _) => hits).As();

        static Fin<GeometryBase> Target(GeometryBase shape, int index)
            => shape is Mesh or Brep ? shape
                : Try.lift(() => Optional<GeometryBase>(Brep.TryConvertBrep(shape)).ToFin(Fault.Of(RhinoReason.Unsupported, shape.ObjectType, index))).Run();

        Fin<ILookup<int, double>> Project(Seq<GeometryBase> shapes)
            => Try.lift(() => {
                Plane level = new(Point3d.Origin, up);
                double lowest = shapes.Min(shape => shape.GetBoundingBox(level).Min.Z) - clearance;
                Seq<Point3d> starts = path.Map(point => point + (lowest - new Vector3d(point) * up) * up).Strict();
                return CurveProjection.Thrown(tolerance, starts, shapes, up).Map(hits => hits.ToLookup(static hit => hit.Source, hit => new Vector3d(hit.Point) * up));
            }).Run();
    }

    private static Seq<(double Share, double Level)> Followed(ILookup<int, double> struck, double[] shares, double start)
        => toSeq(shares.Index()).Fold((Level: start, Steps: Seq<(double Share, double Level)>()), (walked, sample) =>
            struck.Contains(sample.Index) && struck[sample.Index].MinBy(level => double.Abs(level - walked.Level)) is var nearest
                ? (nearest, walked.Steps.Add((sample.Item, nearest)))
                : walked).Steps.Strict();
}
