using System.Runtime.CompilerServices;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Drawing;

namespace Rasm.RhinoCommon.Widgets.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum CurveSnaps {
    None = (int)rhino_snap_curve_flags.none,
    Near = (int)rhino_snap_curve_flags.near,
    Tangent = (int)rhino_snap_curve_flags.tangent,
    Perpendicular = (int)rhino_snap_curve_flags.perpendicular,
    Quadrant = (int)rhino_snap_curve_flags.quadrant,
    Drawn = (int)rhino_snap_curve_flags.drawn,
}

public enum CurveExtent {
    Segment = (int)rhino_snap_curve_extent.segment,
    Infinite = (int)rhino_snap_curve_extent.infinite,
    Ray = (int)rhino_snap_curve_extent.ray,
}

internal closed record TrackShape {
    public sealed record Geometry(Curve Curve) : TrackShape;
    public sealed record Path(Primitive.Path Value) : TrackShape;
    public sealed record Circular(Arc Arc) : TrackShape;
    public sealed record Stationed(Seq<(double Share, Point3d Point)> Stations) : TrackShape;
}

internal sealed record TrackMapping(ScaleCurve Curve, Interval Domain, Scalar From, Scalar To) {
    private Interval Span => new(Curve.Warped(Domain.T0), Curve.Warped(Domain.T1));

    internal bool Variable => Span.IsValid && double.IsNormal(Span.Length) && (From, To) switch {
        (Scalar.Constant { Amount: var first }, Scalar.Constant { Amount: var second })
            => new Interval(first, second) is { IsValid: true, Length: var length } && double.IsNormal(length),
        (Scalar.Constant { Amount: var first }, _) => Rhino.RhinoMath.IsValidDouble(first),
        (_, Scalar.Constant { Amount: var second }) => Rhino.RhinoMath.IsValidDouble(second),
        _ => From != To,
    };

    internal Scalar Forward(Scalar value) => Span.IsValid && double.IsNormal(Span.Length)
        ? From + (To - From) * ((Curve.Warped(value) - Span.T0) / Span.Length) : From;

    internal Scalar Reverse(Scalar station)
        => !Variable ? double.NaN
            : station == From ? Domain.T0
            : station == To ? Domain.T1
            : Curve.Unwarped(Span.T0 + Span.Length * ((station - From) / (To - From)));

    internal Option<double> Mapped(ScalarScope scope, double value)
        => double.IsNormal(To.Value(scope) - From.Value(scope)) ? Conversions.Present(Forward(value).Value(scope)) : None;
}

public sealed record Track {
    internal TrackShape Shape { get; private init; }
    public Scalar From { get; init; }
    public Scalar To { get; init; }
    public ScaleCurve Scaling { get; init; } = new ScaleCurve.Linear();
    public bool ByLength { get; init; } = true;
    internal Seq<TrackMapping> Mappings { get; private init; }
    private Option<double> CapturedLength { get; init; }

    private static readonly ConditionalWeakTable<TrackShape, Lazy<Curve>> s_curves = [];

    public Track(Curve curve, Scalar from, Scalar to) : this(new TrackShape.Geometry(curve), from, to) { }

    public Track(Primitive.Path path, Scalar from, Scalar to)
        : this(new TrackShape.Path(path.Sampled.Map(sample => path with {
            Through = sample.Values.Map((value, index) => new ScalarPoint(
                sample.Across.From + (sample.Across.To - sample.Across.From) * (index / (sample.Values.Count - 1d)),
                sample.Along.From + (sample.Along.To - sample.Along.From) * value, 0d)).Strict(),
            Sampled = None,
        }).IfNone(path)), from, to) { }

    private Track(TrackShape shape, Scalar from, Scalar to) => (Shape, From, To) = (shape, from, to);

    public static Track Around(Circle circle) => Along(new Arc(circle, double.Tau));

    public static Track Along(Arc arc) => new(new TrackShape.Circular(arc), 0d, arc.Angle);

    public Track Calibrated(Interval values, Scalar from, Scalar to, Option<ScaleCurve> curve = default)
        => Calibrated(new TrackMapping(curve.IfNone(static () => new ScaleCurve.Linear()), values, from, to));

    internal Track Calibrated(TrackMapping mapping) => this with { Mappings = mapping.Cons(Mappings).Strict() };

    internal (Scalar From, Scalar To) Domain => (Source(From), Source(To));

    private Scalar Source(Scalar station) => Mappings.Rev().Fold(station, static (value, mapping) => mapping.Reverse(value));

    public static Option<Track> Through(Seq<(double At, Point3d Point)> stations)
        => from first in stations.Head
           from last in stations.Last
           let range = new Interval(first.At, last.At)
           where range.IsValid && double.IsNormal(range.Length)
               && stations.ForAll(static station => Rhino.RhinoMath.IsValidDouble(station.At) && station.Point.IsValid)
           let samples = stations.Map(station => (Share: range.NormalizedParameterAt(station.At), station.Point)).Strict()
           where samples.Zip(samples.Tail).ForAll(static pair => pair.First.Point != pair.Second.Point && pair.Second.Share > pair.First.Share)
           select new Track(new TrackShape.Stationed(samples), first.At, last.At) { ByLength = false };

    private static PolylineCurve Stationed(Seq<(double Share, Point3d Point)> stations) {
        PolylineCurve curve = new(stations.Map(static station => station.Point));
        stations.ToIterable().Iter((station, index) => curve.SetParameter(index, station.Share));
        return curve;
    }

    // --- [CURVES]

    private Fin<Curve> Shaped()
        => Shape switch {
            TrackShape.Geometry { Curve: { Disposed: false } curve } => curve,
            TrackShape.Circular or TrackShape.Stationed => s_curves.GetValue(Shape, static shape => new Lazy<Curve>(() => Built(shape))).Value,
            TrackShape.Geometry or TrackShape.Path => Fault.Of(RhinoReason.Unavailable, Shape),
        };

    internal Curve Built() => Built(Shape);

    private static Curve Built(TrackShape shape) => shape switch {
        TrackShape.Circular { Arc: var arc } => new ArcCurve(arc),
        TrackShape.Stationed { Stations: var stations } => Stationed(stations),
        TrackShape.Geometry or TrackShape.Path => throw new InvalidOperationException(),
    };

    internal Fin<T> OnCurve<T>(ScalarScope scope, Func<Curve, Fin<T>> read) {
        using Curve? curve = Shape is TrackShape.Path { Value: var path } ? path.CurveAt(scope) : null;
        return Shape is TrackShape.Path drawn
            ? Optional(curve).ToFin(Fault.Of(RhinoReason.Missing, drawn.Value)).Bind(read)
            : Shaped().Bind(read);
    }

    internal IO<Track> Captured(ScalarScope scope)
        => from shape in Shape switch {
            TrackShape.Geometry => Owned(IO.lift(() => Shaped().Map(static curve => curve.DuplicateCurve()))),
            TrackShape.Path { Value: var path } => Owned(IO.lift(() => Conversions.Required(path.CurveAt(scope), subject: path))),
            TrackShape.Circular or TrackShape.Stationed => IO.pure(Shape),
        }
           let track = this with {
               Shape = shape,
               From = From.Value(scope),
               To = To.Value(scope),
               Mappings = Mappings.Map(mapping => mapping with { From = mapping.From.Value(scope), To = mapping.To.Value(scope) }).Strict(),
           }
           select ByLength ? track with { CapturedLength = track.Shaped().ToOption().Bind(Length) } : track;

    private static IO<TrackShape> Owned(IO<Curve> curve) => Scopes.Acquired(curve).Map<TrackShape>(static held => new TrackShape.Geometry(held));

    internal IO<Option<GuideConstraint>> Constraint(ScalarScope scope, double value, Point3d grabbed)
        => from track in Shape is TrackShape.Path ? Captured(scope) : IO.pure(this)
           from curve in IO.lift(track.Shaped)
           from station in IO.lift(() => track.Located(scope, curve, value))
           let offset = grabbed - station.Origin
           from trace in offset.IsZero ? IO.pure(curve) :
               Scopes.Acquired(IO.lift(curve.DuplicateCurve)).Bind(held =>
                   Calls.Accepted(() => held.Translate(offset)).Map(_ => held))
           select Some<GuideConstraint>(new GuideGeometry(trace));

    // --- [STATIONS]

    private Scalar Share(Scalar station) {
        Scalar start = Scaling.Warped(From);
        Scalar length = Scaling.Warped(To) - start;
        Scalar moving = (length > 0d) + (length < 0d);
        return moving * (Scaling.Warped(station) - start) / (length + (1d - moving));
    }

    private Fin<double> Share(ScalarScope scope, double value)
        => Mappings.Fold(Conversions.Present(value), (station, mapping) => station.Bind(at => mapping.Mapped(scope, at)))
            .Bind(station => Conversions.Present(Share(station).Value(scope))).ToFin(Fault.Of(RhinoReason.OutOfRange, (From, To, value)));

    public Fin<Plane> At(double value) => At(Seq(value)).Map(static frames => frames[0]);

    public Fin<Seq<Plane>> At(Seq<double> values)
        => values.IsEmpty ? Seq<Plane>() : OnCurve(ScalarScope.Still, curve => Located(ScalarScope.Still, curve, values));

    internal Fin<Plane> Located(ScalarScope scope, Curve curve, double value) => Located(scope, curve, Seq(value)).Map(static frames => frames[0]);

    internal Fin<Seq<Plane>> Located(ScalarScope scope, Curve curve, Seq<double> values)
        => Parameters(scope, curve, values).Bind(parameters => parameters.TraverseM(parameter => Frame(curve, parameter)).As());

    private Fin<double> Parameter(ScalarScope scope, Curve curve, double value) => Parameters(scope, curve, Seq(value)).Map(static found => found[0]);

    private Fin<Seq<double>> Parameters(ScalarScope scope, Curve curve, Seq<double> values)
        => values.TraverseM(value => Share(scope, value)).As().Bind(shares => Parameters(curve, shares));

    private Fin<Seq<double>> Parameters(Curve curve, Seq<double> positions) {
        bool closed = curve.IsClosed;
        Seq<double> shares = positions.Map(share => closed ? share - double.Floor(share) : double.Clamp(share, 0d, 1d));
        return ByLength ? CurveMeasure.NormalizedLength.Parameters(curve, shares).MapFail(error => Fault.Contextualize(error, RhinoReason.Declined, shares))
            : shares.Map(curve.Domain.ParameterAt).Strict();
    }

    internal Fin<Seq<Point3d>> Rail(ScalarScope scope, Curve curve, Interval values, Tolerances tolerances) {
        return from first in Share(scope, values.T0)
               from last in Share(scope, values.T1)
               let span = new Interval(first, last)
               from points in span.IncludesInterval(Interval.ZeroToOne) || (curve.IsClosed && double.Abs(span.Length) >= 1d)
                   ? Traced(curve) : Parameters(curve, [span.Min, span.Max]).Bind(Trimmed)
               select span.IsDecreasing ? points.Rev() : points;

        Fin<Seq<Point3d>> Trimmed(Seq<double> ends) {
            using Curve? trimmed = ends[0] == ends[1] ? null : curve.Trim(ends[0], ends[1]);
            return ends[0] == ends[1] ? ends.Map(curve.PointAt).Strict()
                : Optional(trimmed).ToFin(Fault.Of(RhinoReason.Declined, ends)).Bind(Traced);
        }

        Fin<Seq<Point3d>> Traced(Curve path) => Primitive.Traced(path, tolerances.Absolute, tolerances.Angle)
            .Map(static line => toSeq(line).Strict()).ToFin(Fault.Of(RhinoReason.Declined, path));
    }

    private static Fin<Plane> Frame(Curve curve, double parameter) {
        Vector3d tangent = curve.TangentAt(parameter);
        Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, tangent);
        return Conversions.Present(new Plane(curve.PointAt(parameter), tangent, across.IsTiny() ? Vector3d.CrossProduct(Vector3d.YAxis, tangent) : across))
            .ToFin(Fault.Of(RhinoReason.Declined, parameter));
    }

    internal Option<Func<Scalar, ScalarPoint>> Place
        => Shape switch {
            TrackShape.Circular { Arc: var arc } => Polar(arc),
            TrackShape.Geometry { Curve: { Disposed: false } curve } when ByLength && curve.TryGetArc(out Arc arc) => Polar(arc),
            TrackShape.Geometry { Curve: { Disposed: false } curve } when ByLength && curve.IsLinear() => Straight(curve.PointAtStart, curve.PointAtEnd),
            TrackShape.Path { Value: { Closed: false, Through: [var from, var to] } } => Straight(from, to),
            TrackShape.Stationed { Stations: [var from, var to] } => Straight(from.Point, to.Point),
            TrackShape.Geometry or TrackShape.Path or TrackShape.Stationed => None,
        };

    internal (ScalarPoint Start, ScalarPoint End) Ends
        => Shape switch {
            TrackShape.Geometry { Curve: { Disposed: false } curve } => (curve.PointAtStart, curve.PointAtEnd),
            TrackShape.Geometry => (ScalarPoint.Origin, ScalarPoint.Origin),
            TrackShape.Path { Value: var path } => (path.Through.Head.IfNone(ScalarPoint.Origin), (path.Closed ? path.Through.Head : path.Through.Last).IfNone(ScalarPoint.Origin)),
            TrackShape.Circular { Arc: var arc } => (arc.StartPoint, arc.EndPoint),
            TrackShape.Stationed { Stations: var stations } => (stations[0].Point, stations[^1].Point),
        };

    private Func<Scalar, ScalarPoint> Straight(ScalarPoint from, ScalarPoint to) => at => from.Toward(to, Shared(at).Max(0d).Min(1d));

    private Func<Scalar, ScalarPoint> Polar(Arc arc)
        => at => ScalarPoint.Polar(arc.Plane, arc.Radius, arc.StartAngle + arc.Angle * (arc.IsCircle ? Shared(at) : Shared(at).Max(0d).Min(1d)));

    private Scalar Shared(Scalar at) => Share(Mappings.Fold(at, static (value, mapping) => mapping.Forward(value)));

    // --- [PROJECTION]

    public Fin<(double Value, Plane Frame)> Project(Point3d point, Option<double> near = default, bool local = true)
        => OnCurve(ScalarScope.Still, curve =>
            from reached in Reached(ScalarScope.Still, curve, point, near, local)
            from frame in Frame(curve, reached.Parameter)
            select (reached.Value, Frame: frame));

    private Fin<(double Value, double Parameter)> Reached(ScalarScope scope, Curve curve, Point3d point, Option<double> near, bool local)
        => from parameter in Nearest(scope, curve, point, local ? near : None)
           from value in MeasuredValue(scope, curve, parameter, near)
           select (value, parameter);

    private Fin<double> Nearest(ScalarScope scope, Curve curve, Point3d point, Option<double> near) {
        return Conversions.Present(point).ToFin(Fault.Of(RhinoReason.Invalid, point)).Bind(valid => near.Match(
            Some: value => Parameter(scope, curve, value).Bind<double>(seed => curve.LocalClosestPoint(valid, seed, out double found)
                ? Across(valid, found) : Fault.Of(RhinoReason.Declined, (point, seed))),
            None: () => curve.ClosestPoint(valid, out double found) ? found : Fault.Of(RhinoReason.Declined, point)));

        double Across(Point3d valid, double found) {
            Interval domain = curve.Domain;
            Option<double> opposite = curve.IsClosed switch {
                true when Scalar.Equal(found, domain.T0) => domain.T1,
                true when Scalar.Equal(found, domain.T1) => domain.T0,
                _ => None,
            };
            return opposite.Bind(seed => curve.LocalClosestPoint(valid, seed, out double wrapped)
                && domain.IncludesParameter(wrapped)
                && valid.DistanceToSquared(curve.PointAt(wrapped)) < valid.DistanceToSquared(curve.PointAt(found))
                ? Some(wrapped) : None).IfNone(found);
        }
    }

    private Fin<double> MeasuredValue(ScalarScope scope, Curve curve, double parameter, Option<double> near) {
        Interval domain = curve.Domain;
        Interval range = new(Scaling.Warped(From.Value(scope)), Scaling.Warped(To.Value(scope)));
        return from _ in Fault.Unless(range.IsValid && double.IsNormal(range.Length), RhinoReason.OutOfRange, range)
               from share in (ByLength, parameter) switch {
                   (true, var at) when at <= domain.T0 => 0d,
                   (true, var at) when at >= domain.T1 => 1d,
                   (true, _) => from length in (CapturedLength || Length(curve)).ToFin(Fault.Of(RhinoReason.Declined, curve))
                                from partial in Conversions.Present(curve.GetLength(new Interval(domain.T0, parameter)))
                                    .Filter(static value => value >= 0d).ToFin(Fault.Of(RhinoReason.Declined, parameter))
                                select double.Clamp(partial / length, 0d, 1d),
                   _ => domain.NormalizedParameterAt(parameter),
               }
               from wound in near.Filter(_ => curve.IsClosed).Match(
                   Some: value => Share(scope, value).Map(reference => share + double.Round(reference - share, MidpointRounding.AwayFromZero)),
                   None: () => share)
               from value in Mappings.Rev().Fold(Conversions.Present(Scaling.Unwarped(range.ParameterAt(wound))),
                       (held, mapping) => held.Bind(at => Conversions.Present(mapping.Reverse(at).Value(scope))))
                   .ToFin(Fault.Of(RhinoReason.OutOfRange, (range, wound)))
               select value;
    }

    private static Option<double> Length(Curve curve) => Conversions.Present(curve.GetLength()).Filter(static length => length > 0d);

    internal Fin<double> Moved(ScalarScope scope, double value, Point3d start, Point3d end, bool snapped, Option<double> near = default)
        => OnCurve(scope, curve => {
            Option<double> reference = near | Some(value);
            return (snapped ? end : Parameter(scope, curve, value).Map(parameter => curve.PointAt(parameter) + (end - start)))
                .Bind(at => Reached(scope, curve, at, reference, local: !snapped)).Map(static reached => reached.Value);
        });
}

public sealed record SnapCurve(Track Track) {
    public CurveExtent Extent { get; init; } = CurveExtent.Segment;
    public CurveSnaps Snaps { get; init; } = CurveSnaps.Near;
    public InferenceKinds Inference { get; init; }

    internal IO<Option<Curve>> Placed(ScalarScope scope, Transform placement)
        => Scopes.Acquired(IO.lift(() => Track.OnCurve(scope, static curve => Fin.Succ(curve.DuplicateCurve())).ToOption()))
            .Bind(held => IO.lift(() => held.Filter(curve => placement.IsIdentity || curve.Transform(placement))));

    internal Seq<Point3d> Candidates(Curve curve, Point3d origin, Point3d near, Plane plane)
        => curve.ClosestPoint(near, out double seed) ? Candidates(curve, origin, near, plane, seed).Strict() : [];

    private Seq<Point3d> Candidates(Curve curve, Point3d origin, Point3d near, Plane plane, double seed)
        => Seq(
                Conversions.Present(Snaps.HasFlag(CurveSnaps.Near), seed),
                Snaps.HasFlag(CurveSnaps.Tangent) && curve.GetLocalTangentPoint(origin, seed, out double tangent) ? Some(tangent) : None,
                Snaps.HasFlag(CurveSnaps.Perpendicular) && curve.GetLocalPerpPoint(origin, seed, out double normal) ? Some(normal) : None)
            .Somes().Filter(parameter => curve.Domain.IncludesParameter(parameter)).Map(curve.PointAt)
            + (Snaps.HasFlag(CurveSnaps.Quadrant) && curve.TryGetArc(out Arc arc) ? Quadrants(arc, plane) : [])
            + (Snaps.HasFlag(CurveSnaps.Near) && !curve.IsClosed && Extent is not CurveExtent.Segment
                ? Extended(new Line(curve.PointAtEnd, curve.TangentAtEnd), near).ToSeq()
                    + (Extent is CurveExtent.Infinite ? Extended(new Line(curve.PointAtStart, -curve.TangentAtStart), near).ToSeq() : [])
                : []);

    private static Option<Point3d> Extended(Line ray, Point3d near)
        => ray.ClosestParameter(near) is > 0d and var travel ? Conversions.Present(ray.PointAt(travel)) : None;

    private static Seq<Point3d> Quadrants(Arc arc, Plane plane) {
        Transform project = Transform.PlanarProjection(arc.Plane);
        return Seq(plane.XAxis, -plane.XAxis, plane.YAxis, -plane.YAxis).Map(axis => project * axis)
            .Filter(static axis => axis.Length > Rhino.RhinoMath.ZeroTolerance)
            .Map(axis => arc.Center + arc.Radius / axis.Length * axis)
            .Filter(point => arc.ClosestPoint(point) is { IsValid: true } closest
                && point.DistanceTo(closest) <= Rhino.RhinoMath.ZeroTolerance * arc.Radius);
    }
}
